import Foundation

/// How much faster Cohere's Fast mode can be, for every text that names it.
enum CohereFastModeCopy {
    static let speedup = "5×"
}

/// The sheet reads the same Markdown shipped for this exact GitHub release.
nonisolated struct ReleaseHighlightsContent {
    enum Destination { case history, meetings, meetingSettings, privacy, dictionary, agents, dictations }
    enum Preview { case updates, history, meeting, privacy, savedRecording, callDetection, meetingList, transcriptPages, browserCalls,
                       meetingSearch, meetingNotes, calendarNames, wordPlayback, savedCorrection, agentAccess, newLook, compactRecordings, soundWave, callNames }

    struct Feature: Identifiable {
        let id: Int
        /// `nil` when the release has no illustration for this card: the card shows its text only.
        let preview: Preview?
        let eyebrow: String
        let title: AttributedString
        let detail: AttributedString
        let action: String
        let destination: Destination?
    }

    let displayVersion: String
    let tag: String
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
        return Self(markdown: markdown, displayVersion: UpdateReleaseSelection.displayVersion(version: version, tag: tag), tag: tag)
    }

    init?(markdown: String, displayVersion: String, tag: String? = nil) {
        self.tag = tag ?? "v\(displayVersion)"
        self.displayVersion = displayVersion
        let blocks = ChangelogNote.make(from: markdown, releaseTitle: "", version: "")
        // These headings belong to the bilingual public Markdown format in release-notes.md.
        self.english = Self.subsection(in: blocks, language: "English", heading: "What's new")
        self.russian = Self.subsection(in: blocks, language: "Русский", heading: "Что нового")
        guard self.english.contains(where: { $0.kind == .bullet }), self.russian.contains(where: { $0.kind == .bullet }) else { return nil }
    }

    func notes(for locale: Locale) -> [ChangelogNote] {
        locale.language.languageCode == .russian ? self.russian : self.english
    }

    func subtitle(for locale: Locale) -> AttributedString? {
        let first = self.notes(for: locale).first
        return first?.kind == .paragraph ? first?.text : nil
    }

    func features(for locale: Locale) -> [Feature] {
        let bullets = self.notes(for: locale).filter { $0.kind == .bullet }
        return bullets.prefix(3).enumerated().map { index, bullet in
            let style = self.presentation(for: index)
            var title = AttributedString(style.map { AppLocalization.text($0.eyebrow, locale: locale) } ?? "")
            var detail = bullet.text
            if let lead = detail.runs.first, lead.inlinePresentationIntent?.contains(.stronglyEmphasized) == true {
                let heading = String(detail[lead.range].characters)
                title = AttributedString(heading.last == "." ? String(heading.dropLast()) : heading)
                let remainder = detail[lead.range.upperBound...]
                detail = remainder.characters.firstIndex(where: { !$0.isWhitespace }).map { AttributedString(remainder[$0...]) } ?? AttributedString()
            }
            return Feature(
                id: index,
                preview: style?.preview,
                eyebrow: style?.eyebrow ?? "",
                title: title,
                detail: detail,
                action: style?.action ?? "",
                destination: style?.destination
            )
        }
    }

    /// Whether every card of this release has its own illustration. A release that is missing one
    /// must not ship: see "Highlight cards" in docs/development/release-notes.md.
    var illustratesEveryCard: Bool {
        let count = min(3, self.notes(for: Locale(identifier: "en")).filter { $0.kind == .bullet }.count)
        return (0..<count).allSatisfy { self.presentation(for: $0) != nil }
    }

    // Release-specific illustrations and actions follow FluidVoice’s editorial card contract:
    // each card shows its own feature and its button opens the place in the app where it lives.
    // A card never links to GitHub; the full text is in release history. Without an entry a card
    // shows its text only. The actual user-facing changes always come from this tag’s public Markdown.
    private func presentation(for index: Int) -> (preview: Preview, eyebrow: String, action: String, destination: Destination?)? {
        switch (self.tag, index) {
        case ("v0.5.0", 0): (.meeting, "Automation & storage", "Open settings", .meetingSettings)
        case ("v0.5.0", 1): (.privacy, "Privacy", "Data & Diagnostics", .privacy)
        case ("v0.5.1", 0): (.updates, "Updates", "", nil)
        case ("v0.5.1", 1): (.history, "Languages", "Open release history", .history)
        case ("v0.5.3", 1): (.savedRecording, "Recording", "", nil)
        case ("v0.5.3", 2): (.callDetection, "Call detection", "Open meeting settings", .meetingSettings)
        case ("v0.6.0", 0): (.meetingList, "Meetings", "Open meetings", .meetings)
        case ("v0.6.0", 1): (.transcriptPages, "Transcript", "", nil)
        case ("v0.6.0", 2): (.browserCalls, "Call detection", "Open meetings", .meetings)
        // 0.7.1 only fixes bugs, so it keeps the cards of the main recent features.
        case ("v0.7.0", 0), ("v0.7.1", 0): (.meetingSearch, "Meetings", "Open meetings", .meetings)
        case ("v0.7.0", 1), ("v0.7.1", 1): (.meetingNotes, "Notes", "Open meetings", .meetings)
        case ("v0.7.0", 2), ("v0.7.1", 2): (.calendarNames, "Calendar", "Open meetings", .meetings)
        case ("v0.8.0", 0): (.wordPlayback, "Transcript", "Open meetings", .meetings)
        case ("v0.8.0", 1): (.savedCorrection, "Dictionary", "Open Dictionary", .dictionary)
        case ("v0.8.0", 2): (.agentAccess, "AI Agents", "Open settings", .agents)
        case ("v0.9.0", 0): (.newLook, "Appearance", "", nil)
        case ("v0.9.0", 1): (.wordPlayback, "Transcript", "Open meetings", .meetings)
        case ("v0.9.0", 2): (.agentAccess, "AI Agents", "Open settings", .agents)
        // 0.9.1 has one new feature, so main recent features fill the other two cards.
        case ("v0.9.1", 0): (.agentAccess, "AI Agents", "Open settings", .agents)
        case ("v0.9.1", 1): (.wordPlayback, "Transcript", "Open meetings", .meetings)
        case ("v0.9.1", 2): (.newLook, "Appearance", "", nil)
        // 0.9.2 has one new feature too.
        case ("v0.9.2", 0): (.compactRecordings, "Meetings", "Open meetings", .meetings)
        case ("v0.9.2", 1): (.agentAccess, "AI Agents", "Open settings", .agents)
        case ("v0.9.2", 2): (.wordPlayback, "Transcript", "Open meetings", .meetings)
        case ("v0.9.3", 0): (.wordPlayback, "Transcript", "Open meetings", .meetings)
        case ("v0.9.3", 1): (.compactRecordings, "Meetings", "Open meetings", .meetings)
        case ("v0.9.3", 2): (.agentAccess, "AI Agents", "Open settings", .agents)
        case ("v0.9.4", 0): (.soundWave, "History", "Open history", .dictations)
        case ("v0.9.4", 1): (.agentAccess, "AI Agents", "Open settings", .agents)
        case ("v0.9.4", 2): (.wordPlayback, "Transcript", "Open meetings", .meetings)
        case ("v0.9.5", 0), ("v0.9.6", 0): (.meeting, "Recording", "Open meetings", .meetings)
        case ("v0.9.5", 1), ("v0.9.6", 1): (.callDetection, "Call detection", "Open meeting settings", .meetingSettings)
        case ("v0.9.5", 2), ("v0.9.6", 2): (.agentAccess, "AI Agents", "Open settings", .agents)
        // 0.9.7 has one new feature, so main recent features fill the other two cards.
        case ("v0.9.7", 0): (.callNames, "Meetings", "Open meeting settings", .meetingSettings)
        case ("v0.9.7", 1): (.meeting, "Recording", "Open meetings", .meetings)
        case ("v0.9.7", 2): (.agentAccess, "AI Agents", "Open settings", .agents)
        default: nil
        }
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
