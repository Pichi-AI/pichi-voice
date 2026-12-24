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
    struct Letter: Equatable, Identifiable {
        let id: String
        let words: [String]
    }

    let list: MobileWordList
    var dictionary = MobileWordDictionary.shared
    @Environment(\.theme) private var theme
    @State private var words: [String]?
    @State private var query = ""

    var body: some View {
        let letters = Self.letters(of: self.words ?? [], with: self.query)
        List(letters) { letter in
            Section(letter.id) {
                ForEach(letter.words, id: \.self) { Text($0).font(self.theme.typography.body) }
            }
        }
        .overlay {
            if self.words == nil {
                ProgressView()
            } else if letters.isEmpty {
                ContentUnavailableView { Image(systemName: "magnifyingglass") } description: { Text(AppLocalization.text("No matching words.")) }
            }
        }
        .mobileReadableColumn()
        .searchable(text: self.$query, placement: .navigationBarDrawer(displayMode: .always), prompt: AppLocalization.text("Search words"))
        .modifier(VisibleWayBack())
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        .scrollDismissesKeyboard(.immediately)
        .navigationTitle(self.list.title)
        .accessibilityIdentifier("dictionary.words.page")
        .task { self.words = await self.dictionary.words(of: self.list) }
    }

    /// The words that hold the text somewhere, whatever their capital letters are. "Ё" stands with "Е", as in any dictionary,
    /// and names that begin with a digit or a sign stand together, as in Contacts: "1С", "2ГИС", ".NET".
    static func letters(of words: [String], with query: String) -> [Letter] {
        let query = WordDictionaryIndex.folded(query.trimmingCharacters(in: .whitespacesAndNewlines))
        let found = words.filter { query.isEmpty || WordDictionaryIndex.folded($0).contains(query) }
        func letter(_ word: String) -> String { word.first?.isLetter == true ? WordDictionaryIndex.folded(word.prefix(1)).uppercased() : "#" }
        let groups = Dictionary(grouping: found, by: letter)
        var shown: Set<String> = []
        return found.map(letter).filter { shown.insert($0).inserted }.map { Letter(id: $0, words: groups[$0] ?? []) }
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
