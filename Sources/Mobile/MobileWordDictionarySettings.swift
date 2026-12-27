import SwiftUI

/// Ready-made dictionaries and the person's own words. Everything here is saved as it is done.
struct MobileWordDictionarySettings: View {
    /// The row being typed: one of the words, or a new one.
    private struct Draft: Equatable {
        let id = UUID()
        var word: UUID?
    }

    let showWords: (MobileWordList) -> Void
    @StateObject private var dictionary = MobileWordDictionary.shared
    @Environment(\.theme) private var theme
    @State private var draft: Draft?
    @State private var isChoosingFile = false
    @State private var isLoading = false
    @State private var error: String?

    var body: some View {
        List {
            Section {
                ForEach(self.dictionary.lists) { list in self.row(list) }
                Button { self.isChoosingFile = true } label: {
                    if self.isLoading { ProgressView() } else { Text(AppLocalization.text("dictionary.load")) }
                }.disabled(self.isLoading).accessibilityIdentifier("dictionary.load")
            } header: {
                Text(AppLocalization.text("dictionary.ready"))
            } footer: {
                if let error {
                    Text(error).font(self.theme.typography.caption).foregroundStyle(self.theme.palette.warning)
                        .accessibilityIdentifier("dictionary.load.error")
                } else {
                    MobileSettingsFooter(AppLocalization.text("dictionary.load.hint"))
                }
            }
            Section {
                if let draft, draft.word == nil {
                    self.field(draft, "") { try self.dictionary.add($0) }
                } else {
                    Button(AppLocalization.text("Add word or phrase")) { self.draft = Draft() }.accessibilityIdentifier("dictionary.add")
                }
                ForEach(self.dictionary.words) { entry in self.row(entry) }
            } header: {
                Text(AppLocalization.text("dictionary.own"))
            } footer: {
                if self.dictionary.words.isEmpty { MobileSettingsFooter(AppLocalization.text("dictionary.own.hint")) }
            }
        }
        .mobileSettingsPage()
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(AppLocalization.text("Dictionary"))
        .accessibilityIdentifier("settings.dictionary.detail")
        .fileImporter(isPresented: self.$isChoosingFile, allowedContentTypes: [.text, .json]) { result in
            if case let .success(url) = result { self.load(url) }
        }
        .task { await self.dictionary.count() }
    }

    // MARK: - Ready-made dictionaries

    /// Like an alarm in the Clock: the row opens, the switch in it only switches.
    private func row(_ list: MobileWordList) -> some View {
        HStack(spacing: self.theme.metrics.spacing.md) {
            Button { self.showWords(list) } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(list.title).font(self.theme.typography.body).foregroundStyle(self.theme.palette.primaryText)
                    if let count = self.dictionary.counts[list.id] {
                        HStack(spacing: self.theme.metrics.spacing.xs) {
                            Text(AppLocalization.format("%lld words", Int64(count)))
                            Image(systemName: "chevron.forward").imageScale(.small).accessibilityHidden(true)
                        }
                        .font(self.theme.typography.caption).foregroundStyle(self.theme.palette.secondaryText)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("dictionary.words.\(list.id)")
            Toggle(list.title, isOn: Binding(
                get: { self.dictionary.enabled.contains(list.id) },
                set: { isOn in self.change { try self.dictionary.setEnabled(list, isOn) } }
            ))
            .labelsHidden()
            .accessibilityIdentifier("dictionary.list.\(list.id)")
        }
        .swipeActions {
            if list.isLoaded { self.deletion { try self.dictionary.remove(list) } }
        }
    }

    private func load(_ url: URL) {
        self.isLoading = true
        self.error = nil
        Task {
            defer { self.isLoading = false }
            do { _ = try await self.dictionary.load(url) } catch is CancellationError {} catch { self.error = AppLocalization.text(Self.reason(error)) }
        }
    }

    /// The text that says why a file was refused.
    static func reason(_ error: Error) -> String {
        switch error {
        case WordDictionaryFile.Failure.tooLarge, WordDictionaryFile.Failure.tooManyWords: "dictionary.load.tooLarge"
        default: "dictionary.load.unreadable"
        }
    }

    // MARK: - Own words

    @ViewBuilder private func row(_ entry: MobileWordDictionary.Entry) -> some View {
        if let draft, draft.word == entry.id {
            self.field(draft, entry.replacement) { try self.dictionary.change(entry.id, to: $0) }
        } else {
            Button { self.draft = Draft(word: entry.id) } label: {
                Text(entry.replacement).font(self.theme.typography.body).foregroundStyle(self.theme.palette.primaryText)
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("dictionary.word.\(entry.id)")
            .swipeActions { self.deletion { try self.dictionary.remove(entry.id) } }
        }
    }

    /// Words are often added one after another, so Return after a new one opens the next.
    private func field(_ draft: Draft, _ word: String, save: @escaping (String) throws -> Void) -> some View {
        MobileWordField(word, save: save) { isNextWanted in
            guard self.draft == draft else { return }
            self.draft = isNextWanted && draft.word == nil ? Draft() : nil
        }.id(draft.id)
    }

    private func deletion(_ delete: @escaping () throws -> Void) -> some View {
        Button(AppLocalization.text("Delete"), role: .destructive) { self.change(delete) }
    }

    /// Fails only while the profile is closing, together with this page.
    private func change(_ work: () throws -> Void) { try? work() }
}

/// The words of one dictionary under their first letters, to see what it knows.
struct MobileWordListPage: View {
    nonisolated struct Letter: Equatable, Identifiable, Sendable {
        let id: String
        let words: [String]
    }

    /// Loading a file under the same name replaces its words but preserves the navigation value.
    /// The dictionary rebuilds its index when its lists change. Compare identity without reading it.
    struct Source: Equatable {
        private let list: MobileWordList?
        private let revision: WordIndex

        init(_ list: MobileWordList, in dictionary: MobileWordDictionary) {
            self.list = dictionary.lists.first { $0 == list }
            self.revision = dictionary.everything
        }

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.list == rhs.list && lhs.revision === rhs.revision }

        func search(in dictionary: MobileWordDictionary) async -> Search {
            guard let list else { return Search([]) }
            return Search(await dictionary.words(of: list))
        }
    }

    private struct Request: Equatable {
        let source: Source
        let searchID: ObjectIdentifier
        let query: String
    }

    let list: MobileWordList
    @ObservedObject var dictionary = MobileWordDictionary.shared
    @Environment(\.theme) private var theme
    @State private var loaded: (source: Source, search: Search)?
    @State private var result: (request: Request, matches: Matches)?
    @State private var query = ""

    var body: some View {
        let source = Source(self.list, in: self.dictionary)
        let request = self.loaded.flatMap { loaded in
            loaded.source == source ? Request(source: source, searchID: ObjectIdentifier(loaded.search), query: self.query) : nil
        }
        let matches = self.result?.request == request ? self.result?.matches : nil
        List {
            if let matches {
                ForEach(matches.letters) { letter in
                    Section(letter.id) {
                        ForEach(letter.words, id: \.self) { Text($0).font(self.theme.typography.body) }
                    }
                }
                if !matches.similar.isEmpty {
                    Section {
                        ForEach(Array(matches.similar.enumerated()), id: \.element) { position, word in
                            Text(verbatim: word).font(self.theme.typography.body)
                                .accessibilityIdentifier("dictionary.words.similar.\(position)")
                        }
                    } header: {
                        Text(AppLocalization.text("Similar words"))
                            .accessibilityIdentifier("dictionary.words.similar")
                    }
                }
            }
        }
        .overlay {
            if let matches {
                if matches.letters.isEmpty && matches.similar.isEmpty {
                    ContentUnavailableView { Image(systemName: "magnifyingglass") } description: { Text(AppLocalization.text("No matching words.")) }
                }
            } else {
                ProgressView()
            }
        }
        .mobileReadableColumn()
        .searchable(text: self.$query, placement: .navigationBarDrawer(displayMode: .always), prompt: AppLocalization.text("Search words"))
        .modifier(VisibleWayBack())
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        .scrollDismissesKeyboard(.immediately)
        .navigationTitle(self.list.title)
        .accessibilityIdentifier("dictionary.words.page")
        .task(id: source) {
            // Retry a temporarily unavailable list on the next appearance.
            // A query edit alone does not restart this task.
            guard !Task.isCancelled else { return }
            let search = await source.search(in: self.dictionary)
            guard !Task.isCancelled else { return }
            self.loaded = (source, search)
        }
        .task(id: request) {
            guard let request, let loaded = self.loaded, loaded.source == request.source,
                  let matches = await loaded.search.find(request.query), !Task.isCancelled else { return }
            self.result = (request, matches)
        }
    }

    nonisolated struct Matches: Equatable, Sendable {
        var letters: [Letter] = []
        var similar: [String] = []
    }

    /// One index for the page's current list. Both searches use the same folded spellings.
    actor Search {
        private let words: [String]
        private var index: DictionarySpellingIndex?

        init(_ words: [String]) { self.words = words }

        func find(_ query: String) -> Matches? {
            guard !Task.isCancelled else { return nil }
            let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !self.words.isEmpty else { return self.group(self.words) }

            let index = self.index ?? DictionarySpellingIndex(self.words)
            // Construction can stop early when cancelled. Never cache a partial index.
            guard !Task.isCancelled else { return nil }
            self.index = index
            let exact = index.containing(text)
            guard !Task.isCancelled else { return nil }
            if !exact.isEmpty { return self.group(exact.lazy.map { self.words[$0] }) }

            let similar = index.suggestions(for: text, limit: 5)
            guard !Task.isCancelled else { return nil }
            return Matches(similar: similar.map { self.words[$0] })
        }

        /// "Ё" stands with "Е". Names that begin with a digit or a sign stand together, as in Contacts.
        private func group(_ words: some Sequence<String>) -> Matches? {
            var order: [String] = []
            var groups: [String: [String]] = [:]
            for word in words {
                guard !Task.isCancelled else { return nil }
                let letter = word.first?.isLetter == true ? DictionarySpellingIndex.folded(String(word.prefix(1))).uppercased() : "#"
                if groups[letter] == nil { order.append(letter) }
                groups[letter, default: []].append(word)
            }
            return Matches(letters: order.map { Letter(id: $0, words: groups[$0] ?? []) })
        }
    }
}

/// A search usually hides the button that leads back, and an iPad then shows no other one that ends the search.
private struct VisibleWayBack: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 17.1, *) { content.searchPresentationToolbarBehavior(.avoidHidingContent) } else { content }
    }
}

/// A row being typed. Return or leaving it saves the word. Without a word nothing changes.
private struct MobileWordField: View {
    private let word: String
    private let save: (String) throws -> Void
    private let close: (_ isNextWanted: Bool) -> Void
    @Environment(\.theme) private var theme
    @State private var text: String
    @State private var error: String?
    @State private var isClosed = false
    @FocusState private var isFocused: Bool

    init(_ word: String, save: @escaping (String) throws -> Void, close: @escaping (_ isNextWanted: Bool) -> Void) {
        self.word = word
        self.save = save
        self.close = close
        self._text = State(initialValue: word)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
            if let error {
                Text(error).font(self.theme.typography.caption).foregroundStyle(self.theme.palette.warning)
                    .accessibilityIdentifier("dictionary.word.error")
            }
            TextField(AppLocalization.text("Word or phrase"), text: self.$text)
                .font(self.theme.typography.body)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .focused(self.$isFocused)
                .onSubmit { self.finish(isSubmitted: true) }
                .accessibilityIdentifier("dictionary.word")
        }
        .onAppear { self.isFocused = true }
        .onChange(of: self.isFocused) { _, isFocused in if !isFocused { self.finish(isSubmitted: false) } }
        // Tapping another word takes this row away before it loses the keyboard.
        .onDisappear { self.finish(isSubmitted: false) }
    }

    private func finish(isSubmitted: Bool) {
        guard !self.isClosed else { return }
        let text = self.text.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if !text.isEmpty, text != self.word { try self.save(text) }
            self.isClosed = true
            self.close(isSubmitted && !text.isEmpty)
        } catch {
            self.error = AppLocalization.text(
                error is MobileWordDictionary.Failure && (error as? MobileWordDictionary.Failure) == .alreadyThere
                    ? "Already in Dictionary" : "dictionary.word.invalid"
            )
            self.isFocused = isSubmitted
        }
    }
}
