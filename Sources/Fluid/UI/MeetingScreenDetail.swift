#if os(macOS)
import AppKit
import AVKit
import Combine
import SwiftUI

/// The same meeting route, title editor, notes and profile-bound player as a call.
struct MeetingScreenDetail: View {
    let session: MeetingSession
    let notes: MeetingNotesModel
    let onRename: ((String) -> Void)?
    let store: any MeetingSessionStoring
    @StateObject private var playback: MeetingSegmentPlayback
    @State private var unavailable = false
    @Environment(\.theme) private var theme

    init(session: MeetingSession, notes: MeetingNotesModel, onRename: ((String) -> Void)?,
         store: any MeetingSessionStoring = MeetingSessionStore.shared) {
        self.session = session
        self.notes = notes
        self.onRename = onRename
        self.store = store
        self._playback = StateObject(wrappedValue: MeetingSegmentPlayback(store: store))
    }

    var body: some View {
        FluidScrollView {
            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xl) {
                HStack(spacing: self.theme.metrics.spacing.lg) {
                    MeetingDocumentTitle(title: self.session.displayTitle)
                        .editableTitle(
                            self.session.displayTitle,
                            id: self.session.editableTitleID,
                            enabled: self.onRename != nil,
                            editorFont: .fluidSystem(.largeTitle, design: .serif).weight(.medium),
                            singleClickEnabled: true,
                            onRename: { self.onRename?($0) }
                        )
                        .frame(maxWidth: .infinity, alignment: .leading)
                    MeetingVideoDownload(session: self.session, store: self.store)
                }
                HStack {
                    Text(self.session.startedAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(AppLocalization.locale)))
                    Text("·")
                    Label(MeetingTranscriptExporter.durationText(self.session.duration), systemImage: "clock")
                }
                .font(self.theme.typography.caption)
                .foregroundStyle(self.theme.palette.secondaryText)
                if let player = self.playback.player, self.playback.windowVideo == .completed {
                    MeetingWindowVideoSurface(player: player, showsControls: true)
                        .aspectRatio(16.0 / 9, contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: 600)
                        .accessibilityLabel("Screen recording")
                        .accessibilityIdentifier("meeting.screen.player")
                } else if self.unavailable {
                    FluidWarningLabel(MeetingWindowMovie.Status.unavailable.message)
                } else {
                    ProgressView().frame(maxWidth: .infinity)
                }
                MeetingNotesSection(notes: self.notes)
            }
            .fluidPageContent()
        }
        .task(id: self.session.id) {
            self.unavailable = false
            do {
                try await self.playback.prepareScreenRecording(in: self.session)
            } catch {
                if !Task.isCancelled { self.unavailable = true }
            }
        }
        .onDisappear { self.playback.stop() }
    }
}

struct MeetingVideoDownload: View {
    let session: MeetingSession
    var store: any MeetingSessionStoring = MeetingSessionStore.shared
    @State private var saving = false
    @State private var saved = false
    @State private var failed = false
    @State private var task: Task<Void, Never>?

    var body: some View {
        Button(action: self.chooseFolder) {
            if self.saving {
                ProgressView().controlSize(.small)
            } else {
                Label(self.saved ? AppLocalization.text("Video saved") : AppLocalization.text("Download video"),
                      systemImage: self.saved ? "checkmark" : "arrow.down.to.line")
            }
        }
        .fluidAction()
        .disabled(self.saving)
        .accessibilityIdentifier("meeting.video.download")
        .alert("Could not save the video.", isPresented: self.$failed) { Button("OK", role: .cancel) {} }
        .onDisappear { self.task?.cancel() }
    }

    private func chooseFolder() {
        let profile = PrivateProfileStorage.current
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = AppLocalization.text("Save")
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        guard panel.runModal() == .OK, let folder = panel.url, PrivateProfileStorage.isReadable(profile) else { return }
        self.saving = true
        self.saved = false
        let owner = PrivateProfileOperationOwner(registerForTransitions: true)
        self.task = Task {
            defer { self.saving = false; self.task = nil }
            do {
                _ = try await owner.perform {
                    try await MeetingScreenHistory.download(self.session, into: folder, profile: profile, store: self.store)
                }
                self.saved = true
            } catch {
                if !Task.isCancelled && owner.isCurrent { self.failed = true }
            }
        }
    }
}

/// Removes the call video of the meeting that was confirmed, even when the page has moved on.
@MainActor
final class MeetingVideoDeletionModel: ObservableObject {
    nonisolated deinit {}

    enum Failure { case inUse, other }

    struct Request {
        let session: MeetingSession
        let profile: PrivateProfileSnapshot
    }

    @Published var request: Request?
    @Published var failure: Failure?
    @Published private(set) var videoSessionID: MeetingSessionID?
    @Published private(set) var isDeleting = false
    private var shownSessionID: MeetingSessionID?
    private let store: any MeetingSessionStoring

    init(store: any MeetingSessionStoring = MeetingSessionStore.shared) { self.store = store }

    func check(_ session: MeetingSession) async {
        self.shownSessionID = session.id
        let directory = try? await self.store.existingSessionDirectory(for: session.id, expectedOwnership: session.profileOwnership ?? .guest)
        var hasVideo = false
        if let directory { hasVideo = await Self.hasVideo(in: directory) }
        if !Task.isCancelled { self.videoSessionID = hasVideo ? session.id : nil }
    }

    @concurrent private static func hasVideo(in directory: URL) async -> Bool {
        MeetingVideoPlaybackSource.hasCallVideo(in: directory)
    }

    func ask(about session: MeetingSession) {
        guard !self.isDeleting else { return }
        self.request = Request(session: session, profile: PrivateProfileStorage.current)
    }

    /// Answers whether the video is gone.
    func delete(_ request: Request) async -> Bool {
        guard !self.isDeleting else { return false }
        self.isDeleting = true
        defer { self.isDeleting = false }
        let store = self.store
        let owner = PrivateProfileOperationOwner(registerForTransitions: true)
        do {
            try await owner.perform {
                try await MeetingVideoPlaybackSource.deleteCallVideo(of: request.session, profile: request.profile, store: store)
            }
            if self.videoSessionID == request.session.id { self.videoSessionID = nil }
            return true
        } catch {
            if !(error is CancellationError), owner.isCurrent, self.shownSessionID == request.session.id {
                self.failure = (error as? CocoaError)?.code == .fileWriteNoPermission ? .inUse : .other
            }
            return false
        }
    }
}

struct MeetingVideoDeletion: View {
    /// The files change with these while the page shows the same meeting.
    nonisolated struct Check: Equatable, Sendable {
        let sessionID: MeetingSessionID
        let audioDeletedAt: Date?
        let deletions: Int

        init(_ session: MeetingSession, deletions: Int = 0) {
            self.sessionID = session.id
            self.audioDeletedAt = session.retention.audioDeletedAt
            self.deletions = deletions
        }
    }

    let session: MeetingSession
    let onDelete: () -> Void
    @StateObject private var model: MeetingVideoDeletionModel

    init(session: MeetingSession, store: any MeetingSessionStoring = MeetingSessionStore.shared, onDelete: @escaping () -> Void) {
        self.session = session
        self.onDelete = onDelete
        self._model = StateObject(wrappedValue: MeetingVideoDeletionModel(store: store))
    }

    var body: some View {
        // The stack is there without the button too, or the check would never start.
        HStack(spacing: 0) {
            if self.model.videoSessionID == self.session.id {
                Button { self.model.ask(about: self.session) } label: {
                    if self.model.isDeleting {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Delete video", systemImage: "trash")
                    }
                }
                .fluidAction(.destructive, quiet: true)
                .disabled(self.model.isDeleting)
                .accessibilityIdentifier("meeting.video.delete")
            }
        }
        .task(id: Check(self.session)) { await self.model.check(self.session) }
        .alert(
            "Delete video?",
            isPresented: Binding(get: { self.model.request != nil }, set: { if !$0 { self.model.request = nil } }),
            presenting: self.model.request
        ) { request in
            Button("Cancel", role: .cancel) {}
            // Not cancelled with the page: the person has confirmed it.
            Button("Delete video", role: .destructive) {
                Task { if await self.model.delete(request) { self.onDelete() } }
            }
        } message: { _ in
            Text("The audio and transcript stay; the video is deleted from this Mac.")
        }
        .alert(
            "Could not delete the video.",
            isPresented: Binding(get: { self.model.failure != nil }, set: { if !$0 { self.model.failure = nil } }),
            presenting: self.model.failure
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { failure in
            if failure == .inUse { Text("The video is in use. Close the player and try again.") }
        }
    }
}
#endif
