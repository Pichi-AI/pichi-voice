import Darwin
import Foundation

/// One Markdown file per meeting. Obsidian picks files up from the vault, so it does not need to be running.
nonisolated struct ObsidianMeetingExportDestination: MeetingExportDestination {
    static let destinationID = "obsidian"

    let id = Self.destinationID
    let name = "Obsidian"
    var prepareCommit: @Sendable (URL) throws -> Void = { _ in }
    var readPreferences: @MainActor @Sendable () -> MeetingExportPreferences = {
        SettingsStore.shared.meetingExportPreferences[Self.destinationID] ?? .init()
    }

    private enum WriteError: LocalizedError {
        case folderMissing(URL)

        var errorDescription: String? {
            switch self {
            case let .folderMissing(url): AppLocalization.format("The folder “%@” could not be found.", url.lastPathComponent)
            }
        }
    }

    @MainActor func preferences() -> MeetingExportPreferences {
        self.readPreferences()
    }

    func write(
        _ document: MeetingExportDocument,
        to target: String,
        previous: MeetingExportReceipt?,
        isEdit: Bool
    ) throws -> MeetingExportReceipt {
        let folder = URL(fileURLWithPath: target, isDirectory: true)
        // Never recreate a missing folder: a vault on a disconnected drive would gain a stray copy.
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw WriteError.folderMissing(folder)
        }
        guard FileManager.default.isReadableFile(atPath: folder.path) else { throw WriteError.folderMissing(folder) }
        guard let previous else { return try self.create(document, in: folder) }
        guard let url = try Self.locate(previous.location), try Self.contains(url, in: folder) else {
            guard FileManager.default.isReadableFile(atPath: folder.path) else { throw WriteError.folderMissing(folder) }
            return previous
        }
        var result: Result<MeetingExportReceipt, Error>?
        var error: NSError?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forMerging, error: &error) { coordinated in
            result = Result {
                guard try Self.contains(coordinated, in: folder) else { return previous }
                return try self.update(coordinated, with: document, previous: previous, in: folder)
            }
        }
        if let error { throw error }
        guard let result else { throw CocoaError(.fileWriteUnknown) }
        return try result.get()
    }

    private static func contains(_ note: URL, in folder: URL) throws -> Bool {
        var relation = FileManager.URLRelationship.other
        try FileManager.default.getRelationship(&relation, ofDirectoryAt: folder.resolvingSymlinksInPath(),
                                                toItemAt: note.resolvingSymlinksInPath())
        return relation == .contains
    }

    private func create(_ document: MeetingExportDocument, in folder: URL) throws -> MeetingExportReceipt {
        let date = Self.format(document.startedAt, "yyyy-MM-dd'T'HH:mm:ss")
        let sections = document.sections.sorted { $0.order < $1.order }
        let text = Self.render(date: date, sections: sections)
        for _ in 0..<8 {
            let url = Self.availableURL(for: document, in: folder, current: nil)
            try self.prepareCommit(url)
            guard document.mayWrite() else { throw CancellationError() }
            do {
                try Data(text.utf8).write(to: url, options: .withoutOverwriting)
                return try .init(location: Self.location(of: url), title: document.title, sections: sections)
            } catch CocoaError.fileWriteFileExists { continue }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    private func update(
        _ original: URL,
        with document: MeetingExportDocument,
        previous: MeetingExportReceipt,
        in folder: URL
    ) throws -> MeetingExportReceipt {
        var url = original
        let bytes = try Data(contentsOf: url)
        guard let stored = String(data: bytes, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
        var text = stored
        var sections = previous.sections
        for key in document.removedSectionKeys {
            guard let index = sections.firstIndex(where: { $0.key == key }) else { continue }
            // A copied block, a changed heading or an extra line must never become a deletion target.
            // Derive the exact slot from our receipt, not from the first match in a person's Markdown.
            let ordered = sections.sorted { $0.order < $1.order }
            let date = Self.format(document.startedAt, "yyyy-MM-dd'T'HH:mm:ss")
            let expected = Self.render(date: date, sections: ordered)
            guard text.utf8.elementsEqual(expected.utf8),
                  text.components(separatedBy: "\n## Notes\n").count == 2 else { return previous }
            sections.remove(at: index)
            text = Self.render(date: date, sections: ordered.filter { $0.key != key })
        }
        for section in document.sections.sorted(by: { $0.order < $1.order }) {
            let index = sections.firstIndex { $0.key == section.key }
            if let index, let range = Self.range(of: sections[index].markdown, in: text) {
                text.replaceSubrange(range, with: section.markdown)
                sections[index] = section
            } else if index == nil || document.newSectionKeys.contains(section.key) {
                sections.removeAll { $0.key == section.key }
                Self.insert(section, into: &text, beside: sections)
                sections.append(section)
            }
            // Otherwise the user changed or removed this section in Obsidian, so it stays as they left it.
        }
        if text != stored, try !self.replaceContents(of: url, with: text, matching: bytes, in: folder, document: document) {
            throw CocoaError(.fileWriteUnknown)
        }

        // Only a new title renames the file, so a name the user chose in Obsidian stays.
        if document.title != previous.title {
            let renamed = Self.availableURL(for: document, in: url.deletingLastPathComponent(), current: url)
            if renamed.lastPathComponent != url.lastPathComponent {
                guard try Self.contains(url, in: folder), document.mayWrite() else { throw CancellationError() }
                try FileManager.default.moveItem(at: url, to: renamed)
                url = renamed
            }
        }
        return try .init(location: Self.location(of: url), title: document.title, sections: sections)
    }

    private static func render(date: String, sections: [MeetingExportSection]) -> String {
        (["---\ndate: \(date)\n---"] + sections.map(\.markdown)).joined(separator: "\n\n") + "\n"
    }

    // MARK: - Sections

    /// Whole lines only, so text the user added to the end of a line counts as a change.
    private static func range(of section: String, in text: String) -> Range<String.Index>? {
        var searched = text.startIndex..<text.endIndex
        while let range = text.range(of: section, options: .literal, range: searched) {
            let startsLine = range.lowerBound == text.startIndex || text[text.index(before: range.lowerBound)].isNewline
            let endsLine = range.upperBound == text.endIndex || text[range.upperBound].isNewline
            if startsLine, endsLine { return range }
            searched = range.upperBound..<text.endIndex
        }
        return nil
    }

    private static func insert(_ section: MeetingExportSection, into text: inout String, beside sections: [MeetingExportSection]) {
        let placed = sections.compactMap { known in self.range(of: known.markdown, in: text).map { (order: known.order, range: $0) } }
        // Not right after the previous section, which would cut off text the user added below it.
        if let next = placed.filter({ $0.order > section.order }).min(by: { $0.order < $1.order }) {
            text.insert(contentsOf: "\(section.markdown)\n\n", at: next.range.lowerBound)
        } else {
            text = text.trimmingCharacters(in: .newlines) + "\n\n\(section.markdown)\n"
        }
    }

    // MARK: - Files

    /// A bookmark, so a note moved or renamed in Obsidian is still found.
    private static func location(of url: URL) throws -> String {
        try url.bookmarkData().base64EncodedString()
    }

    private static func locate(_ location: String) throws -> URL? {
        guard let bookmark = Data(base64Encoded: location) else { throw CocoaError(.fileReadCorruptFile) }
        var isStale = false
        let url: URL
        do {
            url = try URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting], bookmarkDataIsStale: &isStale)
            guard try url.checkResourceIsReachable() else { return nil }
        } catch let error as CocoaError where [.fileNoSuchFile, .fileReadNoSuchFile].contains(error.code) {
            return nil
        }
        // Deleting a note moves it to the Mac's trash or the vault's own.
        return url.pathComponents.contains { $0 == ".Trash" || $0 == ".trash" || $0 == ".Trashes" } ? nil : url
    }

    /// Unlike an atomic write, this keeps the file's creation date, which Obsidian sorts by.
    private func replaceContents(of url: URL, with text: String, matching original: Data, in folder: URL,
                                 document: MeetingExportDocument) throws -> Bool {
        let directory = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
        let replacement = directory.appendingPathComponent(UUID().uuidString)
        defer {
            _ = Darwin.unlink(replacement.path)
            _ = Darwin.rmdir(directory.path)
        }
        try Data(text.utf8).write(to: replacement, options: .withoutOverwriting)
        try self.prepareCommit(url)
        guard try Self.contains(url, in: folder) else { throw CancellationError() }
        guard try Data(contentsOf: url) == original else { return false }
        guard document.mayWrite() else { throw CancellationError() }
        _ = try FileManager.default.replaceItemAt(url, withItemAt: replacement)
        return true
    }

    /// The meeting's title. Obsidian shows the file name as the note's title, so a date is added only
    /// when another note already has the name.
    private static func availableURL(for document: MeetingExportDocument, in folder: URL, current: URL?) -> URL {
        let name = self.fileName(for: document.title)
        let dated = "\(name) \(self.format(document.startedAt, "yyyy-MM-dd HH.mm"))"
        var candidates = [name, "\(name) \(self.format(document.startedAt, "yyyy-MM-dd"))", dated]
        var copy = 2
        while true {
            let candidate = candidates.isEmpty ? "\(dated) \(copy)" : candidates.removeFirst()
            if candidates.isEmpty { copy += 1 }
            let url = folder.appendingPathComponent("\(candidate).md")
            // The volume may ignore case, so a change of case only finds the note itself.
            if !FileManager.default.fileExists(atPath: url.path) || url.lastPathComponent.lowercased() == current?.lastPathComponent.lowercased() {
                return url
            }
        }
    }

    /// The title with only what file names cannot hold, and `# ^ |` from Obsidian links, replaced.
    private static func fileName(for title: String) -> String {
        let removed = CharacterSet(charactersIn: "*?\"<>#^").union(.controlCharacters).union(.newlines)
        var name = title
            .replacingOccurrences(of: ": ", with: " - ")
            .components(separatedBy: CharacterSet(charactersIn: "/\\:|")).joined(separator: "-")
            .components(separatedBy: removed).joined(separator: " ")
            .split(separator: " ").joined(separator: " ")
        // A leading dot hides the file.
        name = String(name.drop { $0 == "." || $0 == " " })
        // File names are limited to 255 bytes, and one character can take many.
        while name.utf8.count > 200 {
            name.removeLast()
        }
        return name.isEmpty ? "Meeting" : name
    }

    private static func format(_ date: Date, _ format: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        return formatter.string(from: date)
    }
}
