import Combine
import Foundation
import os

/// Sends finished meetings and new summaries to every destination the user turned on.
@MainActor
final class MeetingExporter: ObservableObject, MeetingLifecycleHook {
    nonisolated deinit {}

    /// Pichi: no destination is offered yet, so nothing is exported and the settings do not show the section.
    /// See docs/development/upstream-sync-802650274.md for what Obsidian still needs.
    static let shared = MeetingExporter(destinations: [])

    @Published private(set) var failures: [String: String] = [:]
    private let store: any MeetingSessionStoring
    private let destinations: [any MeetingExportDestination]
    var offersDestinations: Bool { !self.destinations.isEmpty }
    private let worker = MeetingExportWorker()

    init(store: any MeetingSessionStoring = MeetingSessionStore.shared, destinations: [any MeetingExportDestination]) {
        self.store = store
        self.destinations = destinations
    }

    func meetingFinished(_ session: MeetingSession, in directory: URL) {
        guard MeetingExportRun.canExport(session, profileID: PrivateProfileStorage.current.id) else { return }
        self.export(session.id, firstCompletion: directory)
    }

    func meetingEdited(_ id: MeetingSessionID) {
        self.export(id)
    }

    func meetingSummarized(_ id: MeetingSessionID, kind: MeetingSummaryKind) {
        self.export(id, summary: "summary-\(kind.rawValue)")
    }

    func export(_ id: MeetingSessionID, firstCompletion: URL? = nil, summary: String? = nil, language: String? = nil) {
        let profile = PrivateProfileStorage.current
        guard PrivateProfileStorage.acceptsNewWork else { return }
        let generation = Self.preferenceGeneration.withLock { $0 }
        let admitted: @Sendable () -> Bool = {
            Self.preferenceGeneration.withLock { $0 } == generation
                && PrivateProfileStorage.acceptsNewWork && PrivateProfileStorage.isReadable(profile)
        }
        for destination in self.destinations {
            let preferences = destination.preferences()
            guard preferences.target != nil, !preferences.enabledItems.isEmpty else { continue }
            let job = MeetingExportRun(id: id, preferences: preferences, destination: destination,
                                       store: self.store, profileID: profile.id, admitted: admitted,
                                       summary: summary, language: language ?? AppLocalization.language.rawValue)
            self.worker.enqueue(job, firstCompletion: firstCompletion) { [weak self] failure in
                guard admitted() else { return }
                self?.failures[destination.id] = failure
            }
        }
    }

    func retireProfile() async {
        Self.preferencesChanged()
        self.failures.removeAll()
    }

    func finishPending() async {
        await self.worker.finish()
    }
}

/// The serial queue owns the pending slots and local receipts. A single asynchronous write can be
/// waiting on a vault while the queue records other completions and replaces superseded edits.
private nonisolated final class MeetingExportWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "meeting.export", qos: .utility)
    private struct Key: Hashable {
        let meeting: MeetingSessionID
        let destination: String
    }
    private struct Work: Sendable {
        let job: MeetingExportRun
        let report: @MainActor @Sendable (String?) -> Void
    }
    private var pending: [Key: Work] = [:]
    private var writing = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func enqueue(_ job: MeetingExportRun, firstCompletion: URL?, report: @escaping @MainActor @Sendable (String?) -> Void) {
        self.queue.async {
            if let firstCompletion {
                do { try job.authorize(in: firstCompletion) }
                catch { Task { await report(error.localizedDescription) }; return }
            }
            let key = Key(meeting: job.id, destination: job.destination.id)
            self.pending[key] = Work(job: job, report: report)
            self.startNext()
        }
    }

    func finish() async {
        await withCheckedContinuation { waiter in
            self.queue.async {
                if self.writing { self.waiters.append(waiter) }
                else { waiter.resume() }
            }
        }
    }

    private func startNext() {
        guard !self.writing else { return }
        guard let key = self.pending.keys.first, let work = self.pending.removeValue(forKey: key) else {
            for waiter in self.waiters { waiter.resume() }
            self.waiters.removeAll()
            return
        }
        self.writing = true
        Task.detached(priority: .utility) {
            do {
                if try await work.job.run() { await work.report(nil) }
            } catch {
                await work.report(error.localizedDescription)
            }
            self.queue.async {
                self.writing = false
                self.startNext()
            }
        }
    }
}

nonisolated struct MeetingExportRun: Sendable {
    let id: MeetingSessionID
    let preferences: MeetingExportPreferences
    let destination: any MeetingExportDestination
    let store: any MeetingSessionStoring
    let profileID: String
    let admitted: @Sendable () -> Bool
    let summary: String?
    let language: String

    struct Record: Codable {
        let authorizedItems: Set<MeetingExportItem>?
        let target: String?
        var receipt: MeetingExportReceipt?
        var upToDate: Bool?
    }

    private func recordURL(in directory: URL) -> URL {
        directory.appendingPathComponent("\(self.destination.id)-export.json")
    }

    /// The meeting directory belongs to the completed session, even if its profile has since closed.
    func authorize(in directory: URL) throws {
        let record = Record(authorizedItems: self.preferences.enabledItems, target: self.preferences.target, upToDate: false)
        do {
            try JSONEncoder().encode(record).write(to: self.recordURL(in: directory), options: .withoutOverwriting)
        } catch CocoaError.fileWriteFileExists {
            // A later completion can never replace the original grant.
        }
    }

    static func canExport(_ session: MeetingSession, profileID: String) -> Bool {
        session.state == .completed && session.savesAudio && session.requiresEncryptedPersistence != true
            && (session.profileOwnership ?? .guest).profileID == profileID
    }

    func run() async throws -> Bool {
        guard self.admitted(), let directory = try await self.store.existingSessionDirectory(for: self.id),
              self.admitted() else { return false }
        let url = self.recordURL(in: directory)
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        var record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: url))
        guard let original = record.authorizedItems, let target = record.target, target == self.preferences.target else { return false }
        let items = original.intersection(self.preferences.enabledItems)
        guard !items.isEmpty else { return false }

        if record.upToDate != false {
            record.upToDate = false
            try JSONEncoder().encode(record).write(to: url, options: .atomic)
        }
        guard self.admitted(), let session = try await self.store.loadTranscript(id: self.id),
              Self.canExport(session, profileID: self.profileID), self.admitted() else { return false }

        var sections = Self.meetingSections(for: session, items: items)
        if items.contains(.summary) {
            var summaries = try MeetingSummaryKind.allCases.compactMap { try Self.summarySection($0, directory: directory) }
            if let grounded = try Self.groundedSummary(for: session, directory: directory, language: self.language) {
                summaries.append(grounded)
            }
            if !summaries.isEmpty {
                sections.append(.init(key: "summary", order: 2, markdown: "## Summary"))
                sections += summaries
            }
        }
        let previous = record.receipt
        if !sections.isEmpty || previous != nil {
            var document = MeetingExportDocument(title: "[FluidMeet] \(session.displayTitle)", startedAt: session.startedAt, sections: sections)
            if let summary = self.summary { document.newSectionKeys = [summary] }
            if items.contains(.notes), session.notes?.isEmpty != false { document.removedSectionKeys = ["notes"] }
            document.mayWrite = self.admitted
            guard await self.destination.preferences() == self.preferences, self.admitted() else { return false }
            record.receipt = try await self.destination.write(document, to: target, previous: previous, isEdit: previous != nil)
        }
        guard self.admitted() else { return false }
        record.upToDate = true
        try JSONEncoder().encode(record).write(to: url, options: .atomic)
        return true
    }

    private static func meetingSections(for session: MeetingSession, items: Set<MeetingExportItem>) -> [MeetingExportSection] {
        var sections: [MeetingExportSection] = []
        if items.contains(.transcript), session.transcriptSegments.contains(where: { !$0.isEcho }) {
            sections.append(.init(key: "transcript", order: 0, markdown: MeetingTranscriptExporter.transcriptSection(for: session)))
        }
        if items.contains(.notes), let notes = session.notes, !notes.isEmpty {
            sections.append(.init(key: "notes", order: 1, markdown: "## Notes\n\n\(notes)"))
        }
        return sections
    }

    /// Each summary type is its own section under one heading, so generating one leaves the others alone.
    private static func summarySection(_ kind: MeetingSummaryKind, directory: URL) throws -> MeetingExportSection? {
        let url = directory.appendingPathComponent("manual-summary-\(kind.rawValue).json")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let saved = try JSONDecoder().decode(
            MeetingSummaryController.SavedSummary.self,
            from: Data(contentsOf: url)
        )
        guard saved.isShown else { return nil }
        let title = kind == .custom ? "Custom summary" : kind.title
        let order = 3 + (MeetingSummaryKind.allCases.firstIndex(of: kind) ?? 0)
        // A transcript can steer the model into adding an image or HTML that loads when the note is opened.
        // Entities rather than backslashes, which a backslash already in the text would undo.
        let text = self.safeSummaryMarkdown(saved.text)
        return .init(key: "summary-\(kind.rawValue)", order: order, markdown: "### \(title)\n\n\(text)\n\n*\(saved.notice)*")
    }
}
