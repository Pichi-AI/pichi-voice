import AppKit
import Combine

/// Capture the scope of one destructive confirmation. A changed history must be
/// reviewed again, even if the number of visible rows happens to be the same.
@MainActor
struct HistoryClearRequest {
    let id = UUID()
    let count: Int
    private let store: ObjectIdentifier
    private let revision: UInt64
    private let profile: PrivateProfileSnapshot
    private let projectionRevision: UUID

    static func canRequest(_ history: TranscriptionHistoryStore) -> Bool {
        let profiles = PrivateProfileService.shared
        return !profiles.isTransitioning && profiles.isPrivateDataVisible && PrivateProfileStorage.acceptsNewWork
            && history.hasLoaded && !history.isLoading && !history.entries.isEmpty && history.admittedRecordingWriteCount == 0
    }

    init?(_ history: TranscriptionHistoryStore) {
        guard Self.canRequest(history) else { return nil }
        self.count = history.entries.count
        self.store = ObjectIdentifier(history)
        self.revision = history.clearRevision
        self.profile = PrivateProfileStorage.current
        self.projectionRevision = PrivateProfileService.shared.projectionRevision
    }

    func confirm(in history: TranscriptionHistoryStore) {
        guard self.store == ObjectIdentifier(history), self.revision == history.clearRevision,
              self.projectionRevision == PrivateProfileService.shared.projectionRevision,
              PrivateProfileStorage.isReadable(self.profile), Self.canRequest(history) else { return }
        history.clearAllHistory()
    }
}

// MARK: - Joined history projection lifetime

/// One history view owns its transient payloads and readers. Source replacement is
/// composition-owned; this owner never rebinds an old view to a newly selected profile.
@MainActor
final class HistoryPrivateProjection: ObservableObject, PrivateProfileTransitionParticipant {
    struct Ticket {
        let profile: PrivateProfileSnapshot
        let revision: UUID
    }

    struct Deletion {
        let entryID: UUID
        let ticket: Ticket
        let id = UUID()
    }

    @Published var searchQuery = ""
    @Published var pinnedOnly = false
    @Published var pinRevealRequest: HistoryPinRevealRequest?
    @Published private(set) var pendingDeletion: Deletion?
    @Published var showReportConfirmation = false
    @Published var selectedReportEntry: TranscriptionHistoryEntry?
    /// The entry whose player is open. Whatever closes the player ends its sound at once.
    @Published var audioEntryID: UUID? {
        didSet { if self.audioEntryID == nil { self.playback.stop() } }
    }
    @Published var copiedEntryID: UUID?
    @Published var availableAudioFiles: Set<String> = []
    @Published var audioAvailabilityRevision = UUID()
    @Published var exportError: String?
    @Published var inputText = ""
    @Published var outputText = ""
    @Published var processingModel = ""
    @Published var comment = ""
    @Published var isSending = false
    @Published var errorMessage: String?

    let audioStore: DictationAudioHistoryStore
    let playback = HistoryInlineAudioPlayback()
    var exportPanel: NSSavePanel?
    private let profile: PrivateProfileSnapshot
    private let historyStore: TranscriptionHistoryStore
    private let profiles: PrivateProfileService
    private var retired = false
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var audioScanID: UUID?
    private var copyFeedbackID: UUID?
    private var reportTaskID: UUID?
    private var reportRevision = UUID()
    private var concealObserver: AnyCancellable?

    init() {
        self.profile = PrivateProfileStorage.current
        self.audioStore = DictationAudioHistoryStore.scoped(to: self.profile)
        self.historyStore = TranscriptionHistoryStore.shared
        self.profiles = PrivateProfileService.shared
        self.profiles.register(self)
        // Concealment is synchronous, including a later marker-persistence failure.
        // The registered participant separately joins all retained asynchronous work.
        self.concealObserver = NotificationCenter.default.publisher(for: PrivateProfileService.willConceal)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.retired = true
                    self?.clearTransientState(clearSelection: true)
                }
            }
    }

    var isVisible: Bool {
        !self.retired && self.profiles.isPrivateDataVisible && !self.profiles.isTransitioning &&
            PrivateProfileStorage.acceptsNewWork && PrivateProfileStorage.isReadable(self.profile)
    }

    func capture() -> Ticket? {
        guard self.isVisible else { return nil }
        return Ticket(profile: self.profile, revision: self.profiles.projectionRevision)
    }

    func isCurrent(_ ticket: Ticket) -> Bool {
        self.isVisible && ticket.profile == self.profile &&
            ticket.revision == self.profiles.projectionRevision &&
            PrivateProfileStorage.isReadable(ticket.profile) && !Task.isCancelled
    }

    /// Every view-owned task remains retained until completion, including replaced
    /// scans and cancelled feedback sleeps, so transition cleanup can join all of them.
    @discardableResult
    func start(_ work: @escaping @MainActor (Ticket) async -> Void) -> UUID? {
        guard let ticket = self.capture() else { return nil }
        let id = UUID()
        self.tasks[id] = Task { @MainActor in
            if self.isCurrent(ticket) { await work(ticket) }
            self.tasks.removeValue(forKey: id)
        }
        return id
    }

    func scanAudio(fileNames: [String]) {
        if let id = self.audioScanID { self.tasks[id]?.cancel() }
        let audioStore = self.audioStore
        self.audioScanID = self.start { ticket in
            let available = await HistoryAudioAvailability.scan(fileNames: fileNames) {
                audioStore.audioFileExists(fileName: $0)
            }
            guard self.isCurrent(ticket) else { return }
            self.availableAudioFiles = available
            if let selected = self.historyStore.entries.first(where: { $0.id == self.audioEntryID }),
               let audio = selected.audio, !available.contains(audio.fileName) {
                self.audioEntryID = nil
            }
        }
    }

    /// A row menu can outlive its rendering. Resolve the current entry before
    /// deciding whether a click would also discard a saved or pending recording.
    func requestDeletion(of entryID: UUID) {
        guard let ticket = self.capture(), self.pendingDeletion == nil,
              let entry = self.historyStore.entries.first(where: { $0.id == entryID }) else { return }
        if entry.audio != nil || self.historyStore.hasPendingRecordingWrite(for: entryID) {
            self.pendingDeletion = Deletion(entryID: entryID, ticket: ticket)
        } else {
            self.deleteEntry(entryID)
        }
    }

    func cancelDeletion() { self.pendingDeletion = nil }

    func confirmDeletion(_ request: Deletion) {
        guard request.id == self.pendingDeletion?.id else { return }
        self.pendingDeletion = nil
        guard self.isCurrent(request.ticket), self.historyStore.entries.contains(where: { $0.id == request.entryID }) else { return }
        self.deleteEntry(request.entryID)
    }

    private func deleteEntry(_ entryID: UUID) {
        if self.audioEntryID == entryID { self.audioEntryID = nil }
        self.historyStore.deleteEntry(id: entryID)
    }

    func openAudio(_ entry: TranscriptionHistoryEntry) {
        guard self.isVisible else { return }
        self.playback.start(entry: entry)
        self.audioEntryID = entry.id
    }

    func showCopyFeedback(entryID: UUID) {
        guard self.isVisible else { return }
        if let id = self.copyFeedbackID { self.tasks[id]?.cancel() }
        self.copiedEntryID = entryID
        self.copyFeedbackID = self.start { ticket in
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            guard self.isCurrent(ticket) else { return }
            self.copiedEntryID = nil
        }
    }

    func openReport(_ entry: TranscriptionHistoryEntry) {
        guard self.isVisible else { return }
        self.closeReport()
        self.inputText = entry.rawText
        self.outputText = entry.processedText
        let model = entry.processingModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.processingModel = model.isEmpty ? "unknown" : model
        self.selectedReportEntry = entry
    }

    func closeReport() {
        if let id = self.reportTaskID { self.tasks[id]?.cancel() }
        self.reportTaskID = nil
        self.reportRevision = UUID()
        self.selectedReportEntry = nil
        self.inputText = ""; self.outputText = ""; self.processingModel = ""; self.comment = ""
        self.isSending = false; self.errorMessage = nil
    }

    func sendReport() {
        guard self.isVisible, !self.isSending, self.selectedReportEntry != nil else { return }
        let payload = TranscriptionFeedbackReporter.Payload(
            rawText: self.inputText.trimmingCharacters(in: .whitespacesAndNewlines),
            processedText: self.outputText.trimmingCharacters(in: .whitespacesAndNewlines),
            processingModel: self.processingModel.trimmingCharacters(in: .whitespacesAndNewlines),
            comments: self.comment.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        let reportRevision = self.reportRevision
        self.isSending = true; self.errorMessage = nil
        self.reportTaskID = self.start { ticket in
            do {
                try await TranscriptionFeedbackReporter.submit(payload)
                guard self.isCurrent(ticket), self.reportRevision == reportRevision else { return }
                self.closeReport()
                self.showReportConfirmation = true
            } catch {
                guard self.isCurrent(ticket), self.reportRevision == reportRevision else { return }
                self.errorMessage = error.localizedDescription
                self.isSending = false
            }
        }
    }

    func clearForProjectionChange() {
        self.clearTransientState(clearSelection: true)
    }

    func clearTransientState(clearSelection: Bool = false) {
        for task in self.tasks.values { task.cancel() }
        self.exportPanel?.cancel(nil)
        self.exportPanel = nil
        self.closeReport()
        self.searchQuery = ""; self.pinnedOnly = false; self.pinRevealRequest = nil
        self.pendingDeletion = nil
        self.showReportConfirmation = false
        self.availableAudioFiles = []; self.audioEntryID = nil; self.copiedEntryID = nil
        self.exportError = nil
        self.audioAvailabilityRevision = UUID()
        if clearSelection { self.historyStore.selectedEntryID = nil }
    }

    func prepareForPrivateProfileTransition() async throws {
        self.retired = true
        self.clearTransientState(clearSelection: true)
        let pending = Array(self.tasks.values)
        for task in pending { await task.value }
        self.tasks.removeAll()
        self.audioScanID = nil; self.copyFeedbackID = nil; self.reportTaskID = nil
    }
}
