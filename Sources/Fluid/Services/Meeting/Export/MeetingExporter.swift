import Combine
import Foundation
import os

/// Sends finished meetings and new summaries to every destination the user turned on.
@MainActor
final class MeetingExporter: ObservableObject, MeetingLifecycleHook {
    /// Explicitly nonisolated: on macOS 15.4+ the synthesized main-actor deinit can abort until the OS runtime has the fix (swiftlang/swift#88036).
    nonisolated deinit {}

    static let shared = MeetingExporter(destinations: [ObsidianMeetingExportDestination()], retryDefaults: { SettingsStore.shared.defaults })

    nonisolated enum Trigger: Codable, Equatable {
        case meetingFinished
        case meetingEdited
        case summarySaved(MeetingSummaryKind)
        case groundedSummarySaved(language: String)
    }

    /// Why the latest export failed, by destination ID; cleared when one succeeds.
    @Published private(set) var failures: [String: String] = [:]

    private let store: any MeetingSessionStoring
    let retryDefaults: (() -> UserDefaults)?
    var resumedGeneration: UUID?
    let destinations: [any MeetingExportDestination]
    private var tails: [String: Task<Void, Never>] = [:]
    /// Finished meetings whose export waits for a title generated from the transcript.
    private struct PendingExport {
        let token = UUID()
        let generation = MeetingExporter.preferenceGeneration.withLock { $0 }
        let profile: PrivateProfileSnapshot
        let preferences: [String: MeetingExportPreferences]
    }

    private var awaitingTitle: [MeetingSessionID: PendingExport] = [:]

    init(store: any MeetingSessionStoring = MeetingSessionStore.shared, destinations: [any MeetingExportDestination],
         retryDefaults: (() -> UserDefaults)? = nil) {
        self.retryDefaults = retryDefaults
        self.store = store
        self.destinations = destinations
    }

    /// Waits for the final title, so a new note is not renamed moments after it appears.
    func meetingFinished(_ id: MeetingSessionID, afterTitle: @escaping @MainActor () async -> Void) {
        guard PrivateProfileStorage.acceptsNewWork else { return }
        let pending = PendingExport(
            profile: PrivateProfileStorage.current,
            preferences: Dictionary(uniqueKeysWithValues: self.destinations.map { ($0.id, $0.preferences()) })
        )
        self.awaitingTitle[id] = pending
        Task {
            await afterTitle()
            guard self.awaitingTitle[id]?.token == pending.token else { return }
            self.awaitingTitle[id] = nil
            self.finish(id, pending: pending)
        }
    }

    private func finish(_ id: MeetingSessionID, pending: PendingExport) {
        guard PrivateProfileStorage.isReadable(pending.profile), Self.preferenceGeneration.withLock({ $0 }) == pending.generation else { return }
        self.export(id, .meetingFinished, original: pending.preferences)
    }

    func meetingEdited(_ id: MeetingSessionID) {
        self.export(id, .meetingEdited)
    }

    func meetingSummarized(_ id: MeetingSessionID, kind: MeetingSummaryKind) {
        self.export(id, .summarySaved(kind))
    }

    func export(
        _ id: MeetingSessionID, _ trigger: Trigger, original: [String: MeetingExportPreferences]? = nil
    ) {
        if let pending = self.awaitingTitle.removeValue(forKey: id) { self.finish(id, pending: pending) }
        let profile = PrivateProfileStorage.current
        let generation = Self.preferenceGeneration.withLock { $0 }
        let admitted: @Sendable () -> Bool = {
            Self.preferenceGeneration.withLock { $0 } == generation
                && PrivateProfileStorage.acceptsNewWork && PrivateProfileStorage.isReadable(profile)
        }
        guard admitted() else { return }
        let store = self.store
        for destination in self.destinations {
            let preferences = destination.preferences()
            if let original, original[destination.id] != preferences { continue }
            guard let target = preferences.target, !preferences.enabledItems.isEmpty else { continue }
            let previous = self.tails[destination.id]
            // One at a time per destination, so an older snapshot never lands on top of a newer one
            // and a slow app does not hold up the others.
            self.tails[destination.id] = Task {
                let retry = Retry(id: id, destination: destination.id, preferences: preferences, trigger: trigger)
                // Journal only eligible local records, before waiting behind a stalled vault.
                if self.retryDefaults != nil, admitted(), let session = try? await store.load(id: id),
                   MeetingExportRun.canExport(session, profileID: profile.id), admitted(),
                   destination.preferences() == preferences, !self.retries.contains(retry) {
                    self.retries.append(retry)
                }
                await previous?.value
                guard admitted(), destination.preferences() == preferences else { return }
                do {
                    let exported = try await Task.detached(priority: .utility) {
                        try await MeetingExportRun.run(
                            sessionID: id, trigger: trigger, items: preferences.enabledItems, target: target, destination: destination, store: store, profileID: profile.id, admitted: admitted
                        )
                    }.value
                    guard admitted() else { return }
                    if self.retryDefaults != nil { self.retries.removeAll { $0 == retry } }
                    if exported { self.failures[destination.id] = nil }
                } catch {
                    guard admitted() else { return }
                    self.failures[destination.id] = error.localizedDescription
                    DebugLogger.shared.error("Meeting export to \(destination.name) failed", source: "MeetingExporter")
                }
            }
        }
    }

    func retireProfile() async {
        self.awaitingTitle.removeAll()
        self.resumedGeneration = nil
        // Admission has closed. A detached vault operation must not block switching profiles.
        self.tails.removeAll()
        self.failures.removeAll()
    }

    /// Quit calls this: exports still waiting for a title go out under the current one.
    func finishPending() async {
        let waiting = self.awaitingTitle
        self.awaitingTitle.removeAll()
        for (id, pending) in waiting {
            self.finish(id, pending: pending)
        }
        for tail in self.tails.values {
            await tail.value
        }
    }
}

nonisolated enum MeetingExportRun {
    /// Kept in the meeting's own directory, one per destination.
    private struct Record: Codable {
        /// Set when the meeting ended with export on. Editing an older meeting does not export it.
        var authorizedItems: Set<MeetingExportItem>?
        var target: String?
        var receipt: MeetingExportReceipt?
    }

    static func canExport(_ session: MeetingSession, profileID: String) -> Bool {
        session.state == .completed && session.savesAudio && session.requiresEncryptedPersistence != true
            && (session.profileOwnership ?? .guest).profileID == profileID
    }

    /// Returns false when there was nothing to export.
    static func run(
        sessionID: MeetingSessionID,
        trigger: MeetingExporter.Trigger,
        items: Set<MeetingExportItem>,
        target: String,
        destination: any MeetingExportDestination,
        store: any MeetingSessionStoring,
        profileID: String,
        admitted: @escaping @Sendable () -> Bool
    ) async throws -> Bool {
        guard admitted(), let session = try await store.loadTranscript(id: sessionID),
              self.canExport(session, profileID: profileID), admitted(),
              let directory = try await store.existingSessionDirectory(for: sessionID), admitted()
        else { return false }
        let preferences = MeetingExportPreferences(enabledItems: items, target: target)
        guard await destination.preferences() == preferences, admitted() else { return false }
        let recordURL = directory.appendingPathComponent("\(destination.id)-export.json")
        var record = (try? JSONDecoder().decode(Record.self, from: Data(contentsOf: recordURL))) ?? Record()

        if case .meetingFinished = trigger, !FileManager.default.fileExists(atPath: recordURL.path) {
            record.authorizedItems = items
            record.target = target
            try JSONEncoder().encode(record).write(to: recordURL, options: .atomic)
        }
        // Missing or legacy authorization never grants permission to backfill history.
        guard let original = record.authorizedItems, record.target == target else { return false }
        let items = original.intersection(items)
        guard !items.isEmpty else { return false }
        var isEdit = record.receipt != nil
        var sections: [MeetingExportSection] = []
        var newSectionKeys: Set<String> = []
        switch trigger {
        case .meetingFinished:
            sections = self.meetingSections(for: session, items: items)
        case .meetingEdited:
            isEdit = true
            sections = self.meetingSections(for: session, items: items)
        case let .groundedSummarySaved(language):
            guard items.contains(.summary),
                  let section = try self.groundedSummary(for: session, directory: directory, language: language) else { return false }
            sections = [.init(key: self.summaryHeadingKey, order: 2, markdown: "## Summary"), section]
            newSectionKeys = [section.key]
        case let .summarySaved(kind):
            guard items.contains(.summary) else { return false }
            sections = try self.summarySections(kind, directory: directory)
            newSectionKeys = Set(sections.map(\.key).filter { $0 != self.summaryHeadingKey })
        }
        // An edit without sections can still rename the note.
        guard !sections.isEmpty || (isEdit && record.receipt != nil) else { return false }

        var document = MeetingExportDocument(
            title: "[FluidMeet] \(session.displayTitle)", startedAt: session.startedAt, sections: sections, newSectionKeys: newSectionKeys
        )
        if case .meetingEdited = trigger {
            let managed = items.subtracting([.summary]).map(\.rawValue)
            document.removedSectionKeys = Set(managed).subtracting(sections.map(\.key))
        }
        document.mayWrite = admitted
        guard await destination.preferences() == preferences, admitted() else { return false }
        record.receipt = try await destination.write(document, to: target, previous: record.receipt, isEdit: isEdit)
        guard admitted() else { return false }
        try JSONEncoder().encode(record).write(to: recordURL, options: .atomic)
        return true
    }

    private static let summaryHeadingKey = "summary"

    private static func meetingSections(for session: MeetingSession, items: Set<MeetingExportItem>) -> [MeetingExportSection] {
        var sections: [MeetingExportSection] = []
        if items.contains(.transcript), session.transcriptSegments.contains(where: { !$0.isEcho }) {
            sections.append(.init(key: "transcript", order: 0, markdown: MeetingTranscriptExporter.transcriptSection(for: session)))
        }
        if items.contains(.notes), let notes = session.notes {
            sections.append(.init(key: "notes", order: 1, markdown: "## Notes\n\n\(notes)"))
        }
        return sections
    }

    /// Each summary type is its own section under one heading, so generating one leaves the others alone.
    private static func summarySections(_ kind: MeetingSummaryKind, directory: URL) throws -> [MeetingExportSection] {
        let saved = try JSONDecoder().decode(
            MeetingSummaryController.SavedSummary.self,
            from: Data(contentsOf: directory.appendingPathComponent("manual-summary-\(kind.rawValue).json"))
        )
        guard saved.isShown else { return [] }
        let title = kind == .custom ? "Custom summary" : kind.title
        let order = 3 + (MeetingSummaryKind.allCases.firstIndex(of: kind) ?? 0)
        // A transcript can steer the model into adding an image or HTML that loads when the note is opened.
        // Entities rather than backslashes, which a backslash already in the text would undo.
        let text = self.safeSummaryMarkdown(saved.text)
        return [
            .init(key: self.summaryHeadingKey, order: 2, markdown: "## Summary"),
            .init(key: "summary-\(kind.rawValue)", order: order, markdown: "### \(title)\n\n\(text)\n\n*\(saved.notice)*"),
        ]
    }
}
