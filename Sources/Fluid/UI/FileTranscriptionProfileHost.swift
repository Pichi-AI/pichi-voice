import Combine
import SwiftUI

/// The view owns only local projections and UI work. Composition replaces this owner
/// with the profile-bound history source after activation; a concealed owner never rebinds.
@MainActor
final class FileTranscriptionPrivateProjection: ObservableObject, PrivateProfileTransitionParticipant {
    struct RowMetadata {
        let preview: String
        let fullDate: String
    }

    @Published var selectedFileURL: URL?
    @Published var showingFilePicker = false
    @Published var showingExportDialog = false
    @Published var exportDocument: TranscriptionDocument?
    @Published var exportError: String?
    @Published var showingCopyConfirmation = false
    @Published var isDropTargeted = false
    @Published var dropErrorMessage: String?
    @Published var searchQuery = ""
    @Published var pendingDeleteEntry: FileTranscriptionEntry?
    @Published var showingClearConfirmation = false
    @Published var rowMetadata: [UUID: RowMetadata] = [:]
    @Published var filteredEntries: [FileTranscriptionEntry] = []
    // Only an explicit global-search reveal may move the library viewport.
    @Published var pendingRevealID: UUID?
    let playback = HistoryInlineAudioPlayback()
    /// The transcript whose player is open. Whatever closes the player ends its sound at once.
    @Published var audioEntryID: UUID? {
        didSet { if self.audioEntryID == nil { self.playback.stop() } }
    }
    /// True while the file of the open transcript is found, wherever its owner has moved it since.
    @Published private(set) var canPlaySource = false
    private var source: (entryID: UUID, bookmark: Data)?
    private let profile = PrivateProfileStorage.current
    private let revision = PrivateProfileService.shared.projectionRevision
    private let sourceRevision = PrivateProfileService.shared.sourceRevision
    private let clearReveal: @MainActor () -> Void
    private var concealed = false
    private var uiTasks: [UUID: Task<Void, Never>] = [:]
    private var transcriptionTasks: [UUID: Task<Void, Never>] = [:]

    init(clearReveal: @escaping @MainActor () -> Void) {
        self.clearReveal = clearReveal
        PrivateProfileService.shared.register(self)
    }

    var isCurrent: Bool {
        !self.concealed && PrivateProfileService.shared.isPrivateDataVisible &&
            !PrivateProfileService.shared.isTransitioning &&
            PrivateProfileService.shared.projectionRevision == self.revision &&
            PrivateProfileStorage.acceptsNewWork && PrivateProfileStorage.isReadable(self.profile)
    }

    func performUIWork(_ operation: @escaping @MainActor () async -> Void) {
        guard self.isCurrent else { return }
        let id = UUID()
        self.uiTasks[id] = Task { @MainActor in
            guard !Task.isCancelled, self.isCurrent else { self.uiTasks[id] = nil; return }
            await operation()
            self.uiTasks[id] = nil
        }
    }

    /// Looks for the file of the transcript that is open now. Another one closes the player.
    func findSource(of entry: FileTranscriptionEntry?) {
        self.audioEntryID = nil
        self.canPlaySource = false
        self.source = entry.flatMap { entry in entry.sourceBookmark.map { (entry.id, $0) } }
        guard let source = self.source else { return }
        self.performUIWork {
            let isFound = await Task.detached(priority: .userInitiated) { Self.file(from: source.bookmark) != nil }.value
            if self.isCurrent, self.source?.entryID == source.entryID { self.canPlaySource = isFound }
        }
    }

    func openSource() {
        guard self.isCurrent, let source = self.source else { return }
        self.playback.start { Self.file(from: source.bookmark) }
        self.audioEntryID = source.entryID
    }

    /// Nil when the file is gone, or when another one has taken its name: the times of the words mean nothing there.
    private nonisolated static func file(from bookmark: Data) -> URL? {
        var isStale = false
        guard let file = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                  relativeTo: nil, bookmarkDataIsStale: &isStale),
              let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size == URL.resourceValues(forKeys: [.fileSizeKey], fromBookmarkData: bookmark)?.fileSize else { return nil }
        return file
    }

    func performTranscription(_ operation: @escaping @MainActor () async -> Void) {
        guard self.isCurrent, self.transcriptionTasks.isEmpty else { return }
        let id = UUID()
        // This caller-bound operation drives the existing shared service. Concealment
        // joins it without cancelling provider/capture work owned by that service.
        self.transcriptionTasks[id] = Task { @MainActor in
            if self.isCurrent { await operation() }
            self.transcriptionTasks[id] = nil
        }
    }

    func conceal() {
        let clearsCurrentReveal = !self.concealed && PrivateProfileService.shared.sourceRevision == self.sourceRevision
        self.concealed = true
        self.uiTasks.values.forEach { $0.cancel() }
        self.selectedFileURL = nil
        self.showingFilePicker = false
        self.showingExportDialog = false
        self.exportDocument = nil
        self.exportError = nil
        self.showingCopyConfirmation = false
        self.isDropTargeted = false
        self.dropErrorMessage = nil
        self.searchQuery = ""
        self.pendingDeleteEntry = nil
        self.showingClearConfirmation = false
        self.rowMetadata = [:]
        self.filteredEntries = []
        self.pendingRevealID = nil
        self.findSource(of: nil)
        if clearsCurrentReveal { self.clearReveal() }
    }

    func prepareForPrivateProfileTransition() async throws {
        self.conceal()
        let ui = Array(self.uiTasks.values)
        let transcriptions = Array(self.transcriptionTasks.values)
        for task in ui { await task.value }
        for task in transcriptions { await task.value }
        self.uiTasks = [:]
        self.transcriptionTasks = [:]
        self.conceal()
    }
}

/// Only profile-bound presentation is replaced on successful activation. The
/// injected processing services remain alive under their composition owners.
struct FileTranscriptionProfileHost: View {
    // FileTranscriptionView observes both services. This host only owns profile identity.
    let asrService: ASRService
    let transcriptionService: FileTranscriptionService
    @ObservedObject private var profiles = PrivateProfileService.shared
    @Binding var revealTarget: AppSearchHit.Target?

    init(asrService: ASRService, transcriptionService: FileTranscriptionService,
         revealTarget: Binding<AppSearchHit.Target?> = .constant(nil)) {
        self.asrService = asrService
        self.transcriptionService = transcriptionService
        self._revealTarget = revealTarget
    }

    var body: some View {
        FileTranscriptionView(asrService: self.asrService, transcriptionService: self.transcriptionService,
                              revealTarget: self.$revealTarget)
            .id(self.profiles.sourceRevision)
    }
}

extension View {
    /// A transcript that could not be saved says so, like the other exports of the app.
    func fileExportFailureAlert(_ projection: FileTranscriptionPrivateProjection) -> some View {
        self.alert("Transcript Export Failed", isPresented: Binding(
            get: { projection.exportError != nil },
            set: { if !$0 { projection.exportError = nil } }
        )) {
            Button("OK", role: .cancel) { projection.exportError = nil }
        } message: {
            Text(projection.exportError ?? "")
        }
    }
}
