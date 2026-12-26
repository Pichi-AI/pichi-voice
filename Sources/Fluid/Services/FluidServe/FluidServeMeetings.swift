import Darwin
import Foundation

/// Read-only view of saved meetings for the `pichivoice` command.
///
/// Shares the persisted meeting and grounded-summary codecs with the application.
/// The helper never prepares models, captures audio or writes application data.
nonisolated enum FluidServeMeetings {
    static let toolName = "pichivoice"
    static let accessDefaultsKey = "FluidServeMeetingAccessEnabled"

    struct Speaker: Decodable, Equatable {
        var id: UUID
        var displayName: String
        var isLocalUser: Bool
        var mergedIntoSpeakerID: UUID?
    }

    struct MediaTime: Decodable, Equatable {
        var value: Int64
        var timescale: Int32

        var seconds: TimeInterval {
            self.timescale > 0 ? TimeInterval(self.value) / TimeInterval(self.timescale) : 0
        }
    }

    /// Keeps the canonical segment beside the compatibility fields. The reader never reconstructs
    /// a speaker decision from a reduced DTO or substitutes a presentation choice for evidence.
    struct Segment: Equatable {
        fileprivate let source: MeetingTranscriptSegment

        var start: MediaTime { .init(value: self.source.start.value, timescale: self.source.start.timescale) }
        var end: MediaTime { .init(value: self.source.end.value, timescale: self.source.end.timescale) }
        var speakerID: UUID? { self.source.speakerID }
        var text: String { self.source.text }
        var isLikelyEcho: Bool? { self.source.isLikelyEcho }
        var attributionState: String? { self.source.attributionState?.rawValue }
    }

    struct Meeting: Decodable, Equatable {
        fileprivate let source: MeetingSession
        fileprivate let speakerNames: [SessionSpeakerID: String]
        fileprivate let speakerPresentations: [MeetingTranscriptSegmentID: MeetingSpeakerPresentation]

        init(source: MeetingSession) {
            self.source = source
            self.speakerNames = Dictionary(source.activeSpeakers.map { ($0.id, $0.displayName) }, uniquingKeysWith: { first, _ in first })
            self.speakerPresentations = MeetingTranscriptExporter.speakerPresentations(in: source)
        }

        init(from decoder: Decoder) throws {
            self.init(source: try MeetingSession(from: decoder))
        }

        var id: UUID { self.source.id }
        var title: String { self.source.title }
        var languageCode: String { self.source.languageCode }
        var startedAt: Date { self.source.startedAt }
        var endedAt: Date? { self.source.endedAt }
        var state: String { self.source.state.rawValue }
        var speakers: [Speaker] {
            self.source.speakers.map {
                .init(id: $0.id, displayName: $0.displayName, isLocalUser: $0.isLocalUser,
                      mergedIntoSpeakerID: $0.mergedIntoSpeakerID)
            }
        }
        var transcriptSegments: [Segment] { self.source.transcriptSegments.map { .init(source: $0) } }
        var notes: String? { self.source.notes }

        /// Turns the reader prints: echoes of the other side dropped, oldest first. Equal native
        /// bounds keep source order, matching the shared exporter's chronological projection.
        var turns: [Segment] {
            self.source.transcriptSegments
                .enumerated().filter { !$0.element.isEcho }
                .sorted { ($0.element.start, $0.element.end, $0.offset) < ($1.element.start, $1.element.end, $1.offset) }
                .map { .init(source: $0.element) }
        }

        var activeSpeakers: [Speaker] {
            self.speakers.filter { $0.mergedIntoSpeakerID == nil }
        }

        /// A meeting that was interrupted has no end time; its last turn is the best measure of its length.
        var durationSeconds: TimeInterval {
            if let endedAt = self.endedAt { return max(0, endedAt.timeIntervalSince(self.startedAt)) }
            return self.turns.map(\.end.seconds).max() ?? 0
        }

        /// A meeting that is still being recorded or processed is not served.
        var isFinished: Bool {
            FluidServeMeetings.finishedStates.contains(self.state)
        }
    }

    struct SavedSummary: Equatable {
        var style: String
        var text: String
        var modelName: String?
        var generatedAt: Date?
        /// The transcript or speaker names changed after it was written.
        var isOutdated = false
    }

    // Word-level provenance can exceed 4 MiB in an ordinary long meeting. Each file has its own
    // cap and a manifest over it is skipped. There is no cap on the library as a whole: like the
    // parent's reader, a large library keeps every meeting readable instead of failing every
    // command. The directory entry bound only stops a runaway enumeration.
    static let maximumManifestBytes = 64 * 1024 * 1024
    static let maximumSummaryBytes = 2 * 1024 * 1024
    static let maximumDirectoryEntries = 100_000
    static let finishedStates: Set<String> = ["completed", "interrupted", "failed"]

    struct Entry: Equatable {
        var meeting: Meeting
        var directory: URL
        fileprivate let source: MeetingSession
        fileprivate let ownedRoot: URL
        fileprivate let rootIdentity: FluidServeFileBoundary.Identity
        fileprivate let directoryIdentity: FluidServeFileBoundary.Identity
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.meeting == rhs.meeting && lhs.directory == rhs.directory
                && lhs.rootIdentity == rhs.rootIdentity && lhs.directoryIdentity == rhs.directoryIdentity
        }
    }

    struct SearchHit: Equatable {
        var meeting: Meeting
        var line: String
    }

    enum ReadError: LocalizedError, Equatable {
        case accessOff
        case accessUnavailable
        case noMeetings
        case notFound(String)
        case ambiguous(String, Int)

        var errorDescription: String? {
            switch self {
            case .accessOff:
                return "Meeting sharing is off. Open the application's settings > AI Agents and turn on Meetings."
            case .accessUnavailable:
                return "Could not verify application meeting-sharing permission. The setting may be unset or blocked by a sandbox. "
                    + "Check the application's settings > AI Agents; if sharing is on, check the agent's sandbox permissions. No meeting data was read."
            case .noMeetings:
                return "No finished meetings with a transcript were found."
            case let .notFound(reference):
                return "No meeting matches \"\(reference)\". Run `\(FluidServeMeetings.toolName) meet list` to see the ids."
            case let .ambiguous(reference, count):
                return "\"\(reference)\" matches \(count) meetings. Use more characters of the id."
            }
        }
    }

    /// The enclosing app supplies its trusted AppBrand.storageNamespace. The
    /// helper resolves that same bundle identifier from its real executable path.
    static func defaultRoot(storageNamespace: String, fileManager: FileManager = .default) -> URL {
        let applicationSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return applicationSupport
            .appendingPathComponent(storageNamespace, isDirectory: true)
            .appendingPathComponent("Meetings", isDirectory: true)
    }

    /// This increment serves legacy guest data only. Missing marker preserves existing guest
    /// installations; every malformed, concealed or account marker denies all private reads.
    /// The bounded no-follow reader is shared with meeting manifests.
    static func guestAccessToken(root: URL) throws -> Data {
        struct Marker: Decodable {
            let schemaVersion: Int
            let profileID: String
            let generation: UUID
            let isReadable: Bool
        }
        let legacy: FluidServeFileBoundary.Directory
        do { legacy = try .open(root.deletingLastPathComponent()) }
        catch FluidServeFileBoundary.Rejection.missing { return Data() }
        let profiles: FluidServeFileBoundary.Directory
        do { profiles = try legacy.child("Profiles") }
        catch FluidServeFileBoundary.Rejection.missing { return Data() }
        guard let file = try profiles.read("active-profile-v1.json", maximumBytes: 4_096) else { return Data() }
        guard let marker = try? JSONDecoder().decode(Marker.self, from: file.data),
              marker.schemaVersion == 1, marker.profileID == "guest", marker.isReadable else {
            throw ReadError.accessOff
        }
        return file.data
    }

    /// Reads the switch the way the app itself sees it (including a value an administrator has forced),
    /// never from this helper's own arguments. `UserDefaults`, and `CFPreferencesCopyAppValue` as well when the
    /// helper runs inside the app bundle, also search the argument domain, so a caller could pass
    /// `-FluidServeMeetingAccessEnabled '<true/>'` and switch sharing on.
    /// This is a consent switch, not a lock: anything running as the user could read the files anyway.
    /// A missing value cannot distinguish an unset preference from a sandbox-denied read.
    /// Only an explicit true grants access; nil is unknown, not proof that sharing is off.
    static func isAccessEnabled(bundleIdentifier: String) -> Bool? {
        guard (try? self.guestAccessToken(root: self.defaultRoot(storageNamespace: bundleIdentifier))) != nil else { return false }
        return self.appPreference(self.accessDefaultsKey, bundleIdentifier: bundleIdentifier) as? Bool
    }

    /// The app's own setting: an administrator's forced value, otherwise the user's persistent value.
    /// Never uses `CFPreferencesCopyAppValue`, which also searches this process's argument domain.
    static func appPreference(_ key: String, bundleIdentifier: String) -> CFPropertyList? {
        let cfKey = key as CFString
        let cfApp = bundleIdentifier as CFString
        if CFPreferencesAppValueIsForced(cfKey, cfApp) {
            // Managed values are not visible to CFPreferencesCopyValue for a user/host pair; only
            // CopyAppValue walks that search path, and it also consults argv. Read the Managed
            // Preferences files directly, and fail closed (nil) if the forced value cannot be found
            // rather than returning a stale unmanaged domain value.
            return self.managedPreferenceValue(key, bundleIdentifier: bundleIdentifier)
        }
        return CFPreferencesCopyValue(cfKey, cfApp, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }

    /// Configuration-profile / MDM values for this app. Per-user profiles are preferred over
    /// computer-level ones. Supports both flat keys and the MCX `Forced` / `mcx_preference_settings` shape.
    private static func managedPreferenceValue(_ key: String, bundleIdentifier: String) -> CFPropertyList? {
        let root = "/Library/Managed Preferences"
        let candidates = [
            "\(root)/\(NSUserName())/\(bundleIdentifier).plist",
            "\(root)/\(bundleIdentifier).plist",
        ]
        for path in candidates {
            guard let plist = NSDictionary(contentsOfFile: path) else { continue }
            if let value = plist.object(forKey: key) {
                return value as CFPropertyList
            }
            guard let forced = plist.object(forKey: "Forced") as? [[String: Any]] else { continue }
            for entry in forced {
                if let settings = entry["mcx_preference_settings"] as? [String: Any],
                   let value = settings[key]
                {
                    return value as CFPropertyList
                }
            }
        }
        return nil
    }

    /// This Mac's time zone as the app sees it. A `TZ` variable in an agent's shell must not change
    /// which summaries are marked outdated, so the zone is read from the system setting, not the environment.
    static func systemTimeZone(fileManager: FileManager = .default) -> TimeZone {
        if let target = try? fileManager.destinationOfSymbolicLink(atPath: "/etc/localtime"),
           let range = target.range(of: "/zoneinfo/"),
           let zone = TimeZone(identifier: String(target[range.upperBound...]))
        {
            return zone
        }
        return .current
    }

    // MARK: - Reading

    /// Compatibility convenience for presentation/tests. The actual command uses
    /// checkedEntries so unsafe paths and exceeded bounds produce a failure status.
    static func entries(root: URL, since: Date? = nil, fileManager: FileManager = .default) -> [Entry] {
        (try? self.checkedEntries(root: root, since: since)) ?? []
    }

    static func checkedEntries(root: URL, since: Date? = nil) throws -> [Entry] {
        var entries: [Entry] = []
        try self.forEachCheckedEntry(root: root, since: since) { entries.append($0) }
        return entries.sorted { $0.meeting.startedAt > $1.meeting.startedAt }
    }

    /// The number of meetings checkedEntries would return. Each decoded session is released before
    /// the next manifest is read, so `status` holds one manifest at a time however large the library is.
    static func checkedEntryCount(root: URL) throws -> Int {
        var count = 0
        try self.forEachCheckedEntry(root: root, since: nil) { _ in count += 1 }
        return count
    }

    private static func forEachCheckedEntry(root: URL, since: Date?, _ body: (Entry) -> Void) throws {
        _ = try self.guestAccessToken(root: root)
        let owned: FluidServeFileBoundary.Directory
        do { owned = try .open(root) }
        catch FluidServeFileBoundary.Rejection.missing { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = MeetingSessionDateCodec.decodingStrategy
        for name in try owned.names(maximumEntries: self.maximumDirectoryEntries) {
            try autoreleasepool {
                guard let entry = try self.entry(named: name, in: owned, root: root, decoder: decoder) else { return }
                if let since, entry.meeting.startedAt < since { return }
                body(entry)
            }
        }
    }

    /// One meeting by its full id, without decoding the rest of the library.
    static func checkedEntry(root: URL, id: UUID) throws -> Entry? {
        _ = try self.guestAccessToken(root: root)
        let owned: FluidServeFileBoundary.Directory
        do { owned = try .open(root) }
        catch FluidServeFileBoundary.Rejection.missing { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = MeetingSessionDateCodec.decodingStrategy
        do { return try self.entry(named: id.uuidString, in: owned, root: root, decoder: decoder) }
        catch FluidServeFileBoundary.Rejection.missing { return nil }
    }

    private static func entry(named name: String, in owned: FluidServeFileBoundary.Directory, root: URL,
                              decoder: JSONDecoder) throws -> Entry? {
        guard let id = UUID(uuidString: name) else { return nil }
        let directory = try owned.child(name)
        let manifest: FluidServeFileBoundary.File?
        // An oversized manifest is skipped like an undecodable one; unsafe files still fail the command.
        do { manifest = try directory.read("session.json", maximumBytes: self.maximumManifestBytes) }
        catch FluidServeFileBoundary.Rejection.tooLarge { return nil }
        // The application refuses a meeting marked encrypted that was saved in the clear, so it is not served either.
        guard let file = manifest,
              let session = try? decoder.decode(MeetingSession.self, from: file.data),
              session.id == id, session.requiresEncryptedPersistence != true,
              (try? session.validateTranscriptStructure()) != nil else { return nil }
        let meeting = Meeting(source: session)
        guard meeting.isFinished, !session.transcriptSegments.allSatisfy(\.isEcho) else { return nil }
        return Entry(meeting: meeting, directory: root.appendingPathComponent(name), source: session,
                     ownedRoot: root, rootIdentity: owned.identity, directoryIdentity: directory.identity)
    }

    /// `reference` is `latest`, a full id, or the first characters of one.
    static func resolve(_ reference: String, in entries: [Entry]) throws -> Entry {
        guard !entries.isEmpty else { throw ReadError.noMeetings }
        let wanted = reference.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if wanted.isEmpty || wanted == "latest" { return entries[0] }
        let matches = entries.filter { $0.meeting.id.uuidString.lowercased().hasPrefix(wanted) }
        switch matches.count {
        case 1: return matches[0]
        case 0: throw ReadError.notFound(reference)
        default: throw ReadError.ambiguous(reference, matches.count)
        }
    }

    /// Saved summaries the app itself shows for this meeting: any written by a known provider.
    /// One from before a transcript, speaker or notes edit is marked outdated.
    static func savedSummaries(for entry: Entry, fileManager: FileManager = .default) -> [SavedSummary] {
        (try? self.checkedSavedSummaries(for: entry)) ?? []
    }

    /// Template summaries also need the current prompt contract. The grounded summary is served
    /// only while its citations still match the transcript.
    static func checkedSavedSummaries(for entry: Entry) throws -> [SavedSummary] {
        _ = try self.guestAccessToken(root: entry.ownedRoot)
        guard entry.directory.deletingLastPathComponent().pathComponents == entry.ownedRoot.pathComponents,
              UUID(uuidString: entry.directory.lastPathComponent) == entry.meeting.id else { throw FluidServeFileBoundary.Rejection.unsafe }
        let root = try FluidServeFileBoundary.Directory.open(entry.ownedRoot)
        guard root.identity == entry.rootIdentity else { throw FluidServeFileBoundary.Rejection.changed }
        let directory = try root.child(entry.directory.lastPathComponent)
        guard directory.identity == entry.directoryIdentity else { throw FluidServeFileBoundary.Rejection.changed }
        struct Stored: Decodable {
            var transcriptHash: String
            var transcriptHashVersion: Int?
            var text: String
            var providerID: String?
            var promptVersion: Int?
            var providerName: String?
            var modelName: String?
            var generatedAt: Date?
        }
        let prefix = "manual-summary-"
        let names = try directory.names(maximumEntries: self.maximumDirectoryEntries)
            .filter { $0.hasPrefix(prefix) && $0.hasSuffix(".json") }
        let timeZone = self.systemTimeZone()
        let legacyHash = MeetingSummaryInput.fingerprint(MeetingSummaryInput.transcript(for: entry.source.asSaved, timeZone: timeZone))
        let contentHash = MeetingSummaryInput.contentFingerprint(for: entry.source, timeZone: timeZone)
        // An oversized summary is left out like an undecodable one; unsafe or changed files still fail the command.
        func readSummary(_ name: String) throws -> FluidServeFileBoundary.File? {
            do { return try directory.read(name, maximumBytes: self.maximumSummaryBytes) }
            catch FluidServeFileBoundary.Rejection.tooLarge { return nil }
        }
        var summaries = try names.compactMap { name -> SavedSummary? in
            let style = String(name.dropFirst(prefix.count).dropLast(".json".count))
            guard let file = try readSummary(name),
                  let stored = try? JSONDecoder().decode(Stored.self, from: file.data),
                  stored.providerID != nil, stored.promptVersion == MeetingSummaryInput.currentPromptVersion,
                  !stored.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return nil }
            let currentHash: String?
            switch stored.transcriptHashVersion {
            case nil: currentHash = legacyHash
            case 2: currentHash = contentHash
            default: currentHash = nil
            }
            return SavedSummary(
                style: style,
                text: stored.text,
                modelName: stored.modelName ?? stored.providerName,
                generatedAt: stored.generatedAt,
                isOutdated: stored.transcriptHash != currentHash
            )
        }
        if let file = try readSummary("pichi-meeting-summary.json"),
           let artifact = try? JSONDecoder().decode(PichiMeetingSummaryArtifact.self, from: file.data),
           let current = try? artifact.validated(for: entry.source) {
            summaries.append(SavedSummary(style: "sources",
                text: current.document.copyMarkdown(language: .english, sources: PichiMeetingSummaryInput.citationSources(for: entry.source)),
                modelName: nil, generatedAt: current.generatedAt))
        }
        return summaries
    }

    /// Shared by the app and fv-serve so both build the same summary input. Empty when there are no notes.
    /// Pichi: the text lives in MeetingSummaryInput, which the mobile app shares.
    static func summaryNotesSection(_ notes: String?) -> String {
        MeetingSummaryInput.notesSection(notes)
    }

    /// The exact text the app summarizes. Pichi builds it once in MeetingSummaryInput for the app
    /// and fv-serve alike, in this Mac's time zone, so this only names it for the reader.
    static func summaryInput(for meeting: Meeting, timeZone: TimeZone = FluidServeMeetings.systemTimeZone()) -> String {
        MeetingSummaryInput.transcript(for: meeting.source, timeZone: timeZone)
    }

    // MARK: - Rendering

    /// Reuses the full meeting's reading-owner projection for JSON, search and single lines.
    static func speakerLabel(for segment: Segment, in meeting: Meeting) -> String {
        if let presentation = meeting.speakerPresentations[segment.source.id] {
            return MeetingTranscriptExporter.speakerLabel(for: presentation)
        }
        return MeetingTranscriptExporter.speakerLabel(for: segment.source, in: meeting.source,
                                                      speakerNames: meeting.speakerNames)
    }

    /// Additive CLI JSON projection. The canonical exporter resolves speaker aliases and preserves
    /// native precision and attribution provenance. One ID index avoids a source scan per word.
    static func jsonTurns(for meeting: Meeting, from: TimeInterval? = nil, to: TimeInterval? = nil) throws -> [[String: Any]] {
        let data = try MeetingTranscriptExporter.json(for: meeting.source)
        guard let document = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let segments = document["segments"] as? [[String: Any]] else {
            throw CocoaError(.coderReadCorrupt)
        }
        var exportedByID: [String: [String: Any]] = [:]
        exportedByID.reserveCapacity(segments.count)
        for segment in segments {
            guard let id = segment["id"] as? String else { throw CocoaError(.coderReadCorrupt) }
            exportedByID[id] = segment
        }
        return try meeting.turns.filter { segment in
            segment.start.seconds >= (from ?? 0) && segment.start.seconds <= (to ?? .infinity)
        }.map { segment in
            guard var object = exportedByID[segment.source.id.uuidString] else { throw CocoaError(.coderReadCorrupt) }
            object["speaker"] = Self.speakerLabel(for: segment, in: meeting)
            return object
        }
    }

    static func timestampText(_ seconds: TimeInterval) -> String {
        let total = Self.wholeNumber(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }

    static func line(for segment: Segment, in meeting: Meeting) -> String {
        "[\(self.timestampText(segment.start.seconds))] \(self.speakerLabel(for: segment, in: meeting)): \(segment.text)"
    }

    /// The meeting's notes, or nil when there are none or they are blank.
    static func notes(of meeting: Meeting) -> String? {
        guard let notes = meeting.notes, !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return notes
    }

    /// Notes for `meet show`, between the header and the transcript; empty when there are none.
    static func notesBlock(for meeting: Meeting) -> String {
        guard let notes = self.notes(of: meeting) else { return "" }
        return "Notes written by the user:\n\(notes)\n----------\n"
    }

    /// The shared readable projection groups timed fragments without discarding their evidence.
    /// A range still includes turns by their native start, matching the existing CLI options.
    static func transcript(for meeting: Meeting, from: TimeInterval? = nil, to: TimeInterval? = nil) -> String {
        if from == nil, to == nil {
            return MeetingTranscriptExporter.text(for: meeting.source)
        }
        let segmentIDs = Set(meeting.turns.filter { segment in
            if let from, segment.start.seconds < from { return false }
            if let to, segment.start.seconds > to { return false }
            return true
        }.map { $0.source.id })
        return MeetingTranscriptExporter.text(for: meeting.source, segmentIDs: segmentIDs)
    }

    static func header(for entry: Entry, timeZone: TimeZone = .current) -> String {
        let meeting = entry.meeting
        let speakers = meeting.activeSpeakers.map(\.displayName).joined(separator: ", ")
        return """
        Title: \(meeting.title)
        Id: \(meeting.id.uuidString)
        Date: \(self.dateText(meeting.startedAt, timeZone: timeZone))
        Length: \(self.lengthText(meeting.durationSeconds))
        Speakers: \(speakers.isEmpty ? "unknown" : speakers)
        """
    }

    static func listing(
        _ entries: [Entry],
        timeZone: TimeZone = .current,
        fileManager: FileManager = .default
    ) throws -> String {
        guard !entries.isEmpty else { return "No finished meetings with a transcript were found." }
        var rows = [["ID", "DATE", "LENGTH", "SPEAKERS", "TITLE", "SUMMARIES"]]
        for entry in entries {
            let meeting = entry.meeting
            let summaries = try self.checkedSavedSummaries(for: entry)
                .map { $0.isOutdated ? "\($0.style) (outdated)" : $0.style }
            rows.append([
                String(meeting.id.uuidString.prefix(8)),
                self.dateText(meeting.startedAt, timeZone: timeZone),
                self.lengthText(meeting.durationSeconds),
                String(meeting.activeSpeakers.count),
                meeting.title,
                summaries.isEmpty ? "-" : summaries.joined(separator: ", "),
            ])
        }
        // Widths are counted in characters and cells are only ever widened, so an emoji or a long
        // value is never cut. The last column is left unpadded.
        let widths = (0..<5).map { column in rows.map { $0[column].count }.max() ?? 0 }
        return rows.map { row in
            row.enumerated().map { index, cell in
                index < widths.count ? cell + String(repeating: " ", count: widths[index] - cell.count) : cell
            }.joined(separator: "  ")
        }.joined(separator: "\n")
    }

    /// Case-insensitive search through transcripts, newest meeting first, stopping at `limit` lines.
    static func search(_ query: String, in entries: [Entry], limit: Int) -> [SearchHit] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, limit > 0 else { return [] }
        var hits: [SearchHit] = []
        for entry in entries {
            for segment in entry.meeting.turns where segment.text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                hits.append(SearchHit(meeting: entry.meeting, line: self.line(for: segment, in: entry.meeting)))
                if hits.count == limit { return hits }
            }
        }
        return hits
    }

    static func dateText(_ date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    /// Pichi: a damaged file can hold any number, and converting one that does not fit would stop the process.
    private static func wholeNumber(_ value: Double) -> Int {
        value.isNaN ? 0 : Int(min(max(value, 0), 1e12))
    }

    static func lengthText(_ seconds: TimeInterval) -> String {
        let minutes = Self.wholeNumber((seconds / 60).rounded())
        return minutes < 1 ? "<1 min" : "\(minutes) min"
    }

    // MARK: - Arguments

    /// `90`, `12:30` or `1:02:03` as seconds from the start of the meeting.
    static func seconds(fromClock text: String) -> TimeInterval? {
        let fields = text.split(separator: ":", omittingEmptySubsequences: false)
        let parts = fields.compactMap { Int($0) }.filter { $0 >= 0 }
        guard !parts.isEmpty, parts.count <= 3, parts.count == fields.count else { return nil }
        var seconds = 0
        for part in parts {
            let multiplied = seconds.multipliedReportingOverflow(by: 60)
            guard !multiplied.overflow else { return nil }
            let added = multiplied.partialValue.addingReportingOverflow(part)
            guard !added.overflow else { return nil }
            seconds = added.partialValue
        }
        return TimeInterval(seconds)
    }

    /// `7d`, `24h` or `2026-10-01` as the earliest start time to include.
    static func sinceDate(from text: String, now: Date = Date(), timeZone: TimeZone = .current) -> Date? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let unit = value.last, let amount = Double(value.dropLast()), amount >= 0, amount.isFinite {
            switch unit {
            case "d": return now.addingTimeInterval(-amount * 86_400)
            case "h": return now.addingTimeInterval(-amount * 3600)
            default: break
            }
        }
        // Four-digit year only: "26-1-1" would otherwise parse as the year 26 and filter nothing.
        guard value.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.isLenient = false
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: value)
    }
}
