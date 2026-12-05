import Foundation

/// The sheet reads the same Markdown shipped for this exact GitHub release.
nonisolated struct ReleaseHighlightsContent {
    let displayVersion: String
    private let english: [ChangelogNote]
    private let russian: [ChangelogNote]

    static let current = load(info: Bundle.main.infoDictionary ?? [:], bundle: .main)

    static func load(info: [String: Any], bundle: Bundle) -> Self? {
        guard let version = info["CFBundleShortVersionString"] as? String,
              var tag = (info["AppReleaseTag"] ?? "") as? String else { return nil }
        #if DEBUG
        if tag.isEmpty { tag = "v\(version)" }
        #endif
        guard let identity = UpdateReleaseSelection.pichiVersion(tag), identity.version == version,
              identity.build.map({ $0 == info["CFBundleVersion"] as? String }) ?? true,
              let url = bundle.url(forResource: "PichiReleaseNotes-\(tag)", withExtension: "md"),
              let markdown = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return Self(markdown: markdown, displayVersion: UpdateReleaseSelection.displayVersion(version: version, tag: tag))
    }

    init?(markdown: String, displayVersion: String) {
        self.displayVersion = displayVersion
        let blocks = ChangelogNote.make(from: markdown, releaseTitle: "", version: "")
        // These headings belong to the bilingual public Markdown format in release-notes.md.
        self.english = Self.subsection(in: blocks, language: "English", heading: "What's new")
        self.russian = Self.subsection(in: blocks, language: "Русский", heading: "Что нового")
        guard !self.english.isEmpty, !self.russian.isEmpty else { return nil }
    }

    func notes(for locale: Locale) -> [ChangelogNote] {
        locale.language.languageCode == .russian ? self.russian : self.english
    }

    private static func subsection(in blocks: [ChangelogNote], language: String, heading: String) -> [ChangelogNote] {
        guard let languageIndex = blocks.firstIndex(where: { $0.kind == .heading(level: 2) && String($0.text.characters) == language }) else { return [] }
        let languageSection = blocks[(languageIndex + 1)...].prefix { $0.kind != .heading(level: 2) && $0.kind != .heading(level: 1) }
        guard let start = languageSection.firstIndex(where: {
            $0.kind == .heading(level: 3) &&
                String($0.text.characters).replacingOccurrences(of: "’", with: "'").caseInsensitiveCompare(heading) == .orderedSame
        }) else { return [] }
        return Array(languageSection[(start + 1)...].prefix { $0.kind == .bullet || $0.kind == .paragraph })
    }
}
