#if os(macOS)
import AppKit
import AVKit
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
        panel.prompt = AppLocalization.text("Download")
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
#endif
