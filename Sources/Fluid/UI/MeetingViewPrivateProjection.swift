import AppKit
import Combine

/// Owns only this view's transient payloads and readers, never the capture/coordinator lifetime.
@MainActor
final class MeetingViewPrivateProjection: ObservableObject, PrivateProfileTransitionParticipant {
    struct Stamp {
        let profile: PrivateProfileSnapshot
        let revision: UUID
        let epoch: UUID
    }

    @Published var setupDraft = MeetingTranscriptionSetupDraft(settings: .shared)
    @Published var setupDraftBeforeEditing = MeetingTranscriptionSetupDraft(settings: .shared)
    @Published var pendingBackupSetupRefresh = false
    @Published var pendingSourceChoiceRefresh = false
    @Published var draftMeetingAudioRetentionPolicy = SettingsStore.shared.meetingAudioRetentionPolicy
    @Published var isShowingMeetingSettings = false
    @Published var actionErrorMessage: String?
    @Published var selectedHistorySessionID: MeetingSessionID?
    /// The meetings that stop, process or finish behind the page; see `MeetingPageFocus`.
    @Published var leftSessionIDs: Set<MeetingSessionID> = []
    @Published var resumedSummarySession: MeetingSession?
    /// The meeting whose page the person left while its summary was being written.
    var leftSummarySessionID: MeetingSessionID?
    @Published var pendingDeleteSession: MeetingSession?
    @Published var pendingDeleteAudioSession: MeetingSession?
    @Published var renameSessionID: MeetingSessionID?
    @Published var renameSource: MeetingSession?
    @Published var renameDraft = ""
    /// What the open meeting was found with in the list, which keeps its own search.
    @Published var searchText = ""
    /// The meeting list has been on screen, so it stays built behind an open meeting. Read by the next update, not a reason for one.
    var hasShownHome = false
    private var epoch = UUID()
    private var tasks: [UUID: Task<Void, Never>] = [:]
    /// The tasks among them that write into a folder the person chose.
    private var exports: Set<UUID> = []
    private var panel: NSSavePanel?

    init() { PrivateProfileService.shared.register(self) }

    func capture() -> Stamp? {
        let service = PrivateProfileService.shared
        let profile = PrivateProfileStorage.current
        guard service.isPrivateDataVisible, !service.isTransitioning,
              PrivateProfileStorage.acceptsNewWork, PrivateProfileStorage.isReadable(profile) else { return nil }
        return Stamp(profile: profile, revision: service.projectionRevision, epoch: epoch)
    }

    func accepts(_ stamp: Stamp?) -> Bool {
        guard let stamp, !Task.isCancelled else { return false }
        let service = PrivateProfileService.shared
        return stamp.epoch == epoch && stamp.revision == service.projectionRevision &&
            service.isPrivateDataVisible && !service.isTransitioning &&
            PrivateProfileStorage.acceptsNewWork && PrivateProfileStorage.isReadable(stamp.profile) &&
            PrivateProfileStorage.current == stamp.profile
    }

    /// A quit stops an export and joins it.
    func run(isExport: Bool = false, _ operation: @escaping @MainActor (Stamp) async -> Void) {
        guard let stamp = capture() else { return }
        let id = UUID()
        if isExport { exports.insert(id) }
        tasks[id] = Task { @MainActor in
            defer { self.tasks.removeValue(forKey: id); self.exports.remove(id) }
            guard self.accepts(stamp) else { return }
            await operation(stamp)
        }
    }

    func result<Value: Sendable>(_ operation: @escaping @MainActor (Stamp) async -> Value?) async -> Value? {
        guard let stamp = capture() else { return nil }
        let id = UUID()
        let task = Task { @MainActor in
            guard self.accepts(stamp) else { return Optional<Value>.none }
            return await operation(stamp)
        }
        // The wrapper propagates cancellation and joins the typed child before source replacement.
        tasks[id] = Task {
            await withTaskCancellationHandler { _ = await task.value } onCancel: { task.cancel() }
        }
        defer { tasks.removeValue(forKey: id) }
        let value = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        return accepts(stamp) ? value : nil
    }

    func retainPanel(_ panel: NSSavePanel) { self.panel = panel }
    func releasePanel() { panel = nil }

    func clearPayloads() {
        selectedHistorySessionID = nil; leftSessionIDs = []; resumedSummarySession = nil; leftSummarySessionID = nil
        pendingDeleteSession = nil; pendingDeleteAudioSession = nil
        renameSessionID = nil; renameSource = nil; renameDraft = ""; searchText = ""; actionErrorMessage = nil
        isShowingMeetingSettings = false; pendingBackupSetupRefresh = false; pendingSourceChoiceRefresh = false
        draftMeetingAudioRetentionPolicy = SettingsStore.shared.meetingAudioRetentionPolicy
        // Clear private titles and unsaved settings without writing into any profile's defaults.
        setupDraft = MeetingTranscriptionSetupDraft(settings: .shared)
        setupDraft.title = MeetingTranscriptionSetupDraft.defaultTitle(mode: setupDraft.mode, applicationDisplayName: nil)
        setupDraft.titleWasEdited = false
        setupDraftBeforeEditing = setupDraft
    }

    func prepareForPrivateProfileTransition() async throws {
        epoch = UUID()
        panel?.cancel(nil); panel = nil
        clearPayloads()
        let owned = Array(tasks.values)
        for task in owned { task.cancel() }
        for task in owned { await task.value }
        clearPayloads()
    }
}

extension MeetingViewPrivateProjection: PrivateProfileOutsideWork {
    /// An export stages copies of private sound in a hidden folder there and removes it when it ends.
    func endOutsideWork() async {
        let owned = exports.compactMap { tasks[$0] }
        for task in owned { task.cancel() }
        for task in owned { await task.value }
    }
}
