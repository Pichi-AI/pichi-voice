import SwiftUI
import UniformTypeIdentifiers

enum FileTranscriptionSearchReveal {
    static func transcriptID(_ target: AppSearchHit.Target?) -> UUID? {
        guard case let .transcript(id) = target else { return nil }
        return id
    }
}

/// NSItemProvider may finish after cancellation. Its callback owns no view state;
/// cancellation resumes and joins our UI waiter, and late URLs are discarded.
private final nonisolated class FileTranscriptionDropRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private var continuation: CheckedContinuation<URL?, Never>?
    private var progress: Progress?

    @MainActor
    func load(_ provider: NSItemProvider) async -> URL? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<URL?, Never>) in
                self.lock.lock()
                if self.completed {
                    self.lock.unlock()
                    continuation.resume(returning: nil)
                    return
                }
                self.continuation = continuation
                self.lock.unlock()
                let progress = provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                    self.finish(data.flatMap { URL(dataRepresentation: $0, relativeTo: nil) })
                }
                self.lock.lock()
                let completed = self.completed
                if !completed { self.progress = progress }
                self.lock.unlock()
                if completed { progress.cancel() }
            }
        } onCancel: {
            self.finish(nil)
        }
    }

    private func finish(_ url: URL?) {
        self.lock.lock()
        guard !self.completed else { self.lock.unlock(); return }
        self.completed = true
        let continuation = self.continuation
        let progress = self.progress
        self.continuation = nil
        self.progress = nil
        self.lock.unlock()
        if url == nil { progress?.cancel() }
        continuation?.resume(returning: url)
    }
}

struct FileTranscriptionView: View {
    @ObservedObject var asrService: ASRService
    @ObservedObject private var transcriptionService: FileTranscriptionService
    @ObservedObject private var fileHistoryStore: FileTranscriptionHistoryStore
    @ObservedObject private var settings = SettingsStore.shared
    @ObservedObject private var profiles = PrivateProfileService.shared
    @StateObject private var privateProjection: FileTranscriptionPrivateProjection
    @Binding private var revealTarget: AppSearchHit.Target?
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var interfaceLocale

    init(asrService: ASRService, transcriptionService: FileTranscriptionService, revealTarget: Binding<AppSearchHit.Target?> = .constant(nil)) {
        let historyStore = FileTranscriptionHistoryStore.shared
        self._fileHistoryStore = ObservedObject(wrappedValue: historyStore)
        self._privateProjection = StateObject(wrappedValue: FileTranscriptionPrivateProjection(clearReveal: {
            revealTarget.wrappedValue = nil
            historyStore.selectedEntryID = nil
        }))
        self._revealTarget = revealTarget
        self.asrService = asrService
        _transcriptionService = ObservedObject(wrappedValue: transcriptionService)
    }

    // Other presentation state lives in privateProjection. Concealment clears these in body.
    @State private var openTranscriptID: UUID?
    @State private var speakerEditor: SpeakerEditorRequest?
    @State private var correctionStatus: TranscriptCorrectionStatus?

    private struct SpeakerEditorRequest: Identifiable {
        let entry: FileTranscriptionEntry
        let focusedSpeaker: String?
        var id: UUID {
            self.entry.id
        }
    }

    @State private var librarySections: [FileTranscriptDaySection] = []

    private func updateSearchResults(entries: [FileTranscriptionEntry]) {
        guard self.privateProjection.isCurrent else { return }
        let query = self.privateProjection.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let filteredEntries = query.isEmpty ? entries : entries.filter {
            $0.displayTitle.localizedStandardContains(query) || $0.fileName.localizedStandardContains(query) || $0.text.localizedStandardContains(query)
        }
        let calendar = Calendar.current
        self.librarySections = Dictionary(grouping: filteredEntries) { calendar.startOfDay(for: $0.timestamp) }
            .sorted { $0.key > $1.key }
            .map { FileTranscriptDaySection(date: $0.key, entries: $0.value) }
    }

    private var selectedEntry: FileTranscriptionEntry? {
        guard let id = self.openTranscriptID else { return nil }
        return self.fileHistoryStore.entries.first { $0.id == id }
    }

    nonisolated enum ExportFormat: String, CaseIterable {
        case text = "Text (.txt)"
        case json = "JSON (.json)"

        var fileExtension: String {
            switch self {
            case .text: return "txt"
            case .json: return "json"
            }
        }
    }

    private var selectedFileIsVideo: Bool {
        guard let fileExtension = self.privateProjection.selectedFileURL?
            .pathExtension.lowercased()
        else { return false }
        return UTType(filenameExtension: fileExtension)?.conforms(to: .movie) ?? false
    }

    private var conflictingActivity: ASRExclusiveActivity? {
        guard let activity = self.asrService.activeExclusiveActivity,
              activity != .fileTranscription
        else {
            return nil
        }
        return activity
    }

    var body: some View {
        Group {
            if self.privateProjection.isCurrent {
                self.privateContent
            }
        }
        .onChange(of: self.profiles.projectionRevision) { _, _ in
            if !self.privateProjection.isCurrent {
                self.privateProjection.conceal()
                self.openTranscriptID = nil
                self.speakerEditor = nil
                self.librarySections = []
            }
        }
        .onChange(of: self.openTranscriptID) { _, _ in
            self.correctionStatus = nil
            self.privateProjection.findSource(of: self.selectedEntry)
        }
        .onDisappear { self.privateProjection.audioEntryID = nil }
    }

    @ViewBuilder
    private var privateContent: some View {
        let entry = self.selectedEntry
        let isShowingHome = entry == nil
        ZStack {
            // Retain the native library viewport while reading a document.
            self.transcriptHome
                .modifier(FluidKeptBehindDetail(isShown: isShowingHome))
            if let entry {
                self.transcriptDetail(entry: entry)
                    .searched(for: self.privateProjection.searchQuery, in: entry.id, opened: AppSearchService.shared.openedResults,
                              elsewhere: { AppSearchService.shared.takeWords(thatOpened: .transcript(entry.id)) })
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(self.pageAnimation, value: isShowingHome)
        .background(self.theme.palette.contentBackground)
        .clipped()
        .overlay(alignment: .topTrailing) {
            if self.privateProjection.showingCopyConfirmation {
                Text("Copied!")
                    .font(self.theme.typography.caption)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(self.theme.palette.accent)
                    .foregroundStyle(self.theme.palette.accentForeground)
                    .cornerRadius(8)
                    .padding()
                    .transition(self.reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .sheet(item: self.$speakerEditor) { request in
            FileTranscriptSpeakersSheet(
                entry: request.entry,
                focusedSpeaker: request.focusedSpeaker,
                onSave: { names in
                    if self.privateProjection.isCurrent {
                        self.fileHistoryStore.renameSpeakers(entryID: request.entry.id, names: names)
                    }
                    self.speakerEditor = nil
                },
                onCancel: { self.speakerEditor = nil }
            )
        }
        .fileExporter(
            isPresented: self.$privateProjection.showingExportDialog,
            document: self.privateProjection.exportDocument,
            contentType: self.privateProjection.exportDocument?.format == .json ? .json : .plainText,
            defaultFilename: self.privateProjection.exportDocument?.defaultFilename
        ) { exportCompletion in
            guard self.privateProjection.isCurrent else { return }
            switch exportCompletion {
            case .success:
                DebugLogger.shared.info("File exported successfully", source: "FileTranscriptionView")
            case let .failure(error):
                DebugLogger.shared.error("Export failed: \(error)", source: "FileTranscriptionView")
                self.privateProjection.exportError = error.localizedDescription
            }
            self.privateProjection.exportDocument = nil
        }
        .fileImporter(
            isPresented: self.$privateProjection.showingFilePicker,
            allowedContentTypes: FileTranscriptionService.allowedContentTypes,
            allowsMultipleSelection: false
        ) { result in
            guard self.privateProjection.isCurrent else { return }
            switch result {
            case let .success(urls):
                if let url = urls.first {
                    self.privateProjection.selectedFileURL = url
                    self.transcriptionService.reset()
                }
            case let .failure(error):
                DebugLogger.shared.error("File picker error: \(error)", source: "FileTranscriptionView")
            }
        }
        .fileExportFailureAlert(self.privateProjection)
        .onReceive(self.fileHistoryStore.entriesPublisher) { entries in
            guard self.privateProjection.isCurrent else { return }
            self.privateProjection.rowMetadata = Dictionary(entries.map { entry in
                (entry.id, self.metadata(for: entry))
            }, uniquingKeysWith: { _, latest in latest })
            self.updateSearchResults(entries: entries)
            if let id = self.openTranscriptID, !entries.contains(where: { $0.id == id }) {
                self.openTranscriptID = nil
            }
        }
        .onChange(of: self.revealTarget, initial: true) { _, _ in
            guard self.privateProjection.isCurrent, let id = FileTranscriptionSearchReveal.transcriptID(self.revealTarget) else { return }
            self.privateProjection.searchQuery = ""
            self.updateSearchResults(entries: self.fileHistoryStore.entries)
            if self.fileHistoryStore.entries.contains(where: { $0.id == id }) {
                self.openTranscript(id: id)
            }
            self.revealTarget = nil
        }
        .onChange(of: self.privateProjection.searchQuery) { _, _ in
            self.updateSearchResults(entries: self.fileHistoryStore.entries)
        }
        .onChange(of: self.interfaceLocale) { _, _ in
            guard self.privateProjection.isCurrent else { return }
            self.privateProjection.rowMetadata = Dictionary(self.fileHistoryStore.entries.map { ($0.id, self.metadata(for: $0)) }, uniquingKeysWith: { _, latest in latest })
        }
        .onChange(of: self.transcriptionService.isTranscribing) { _, isTranscribing in
            guard self.privateProjection.isCurrent else { return }
            if isTranscribing {
                AccessibilityNotification.Announcement(AppLocalization.text("File transcription started")).post()
            } else if let result = self.transcriptionService.result,
                      self.fileHistoryStore.entries.contains(where: { $0.id == result.id })
            {
                self.openTranscript(id: result.id)
                self.privateProjection.selectedFileURL = nil
            }
        }
        .onChange(of: self.transcriptionService.result?.id) { _, resultID in
            guard self.privateProjection.isCurrent, resultID != nil else { return }
            self.privateProjection.searchQuery = ""
            AccessibilityNotification.Announcement(AppLocalization.text("File transcription complete")).post()
        }
        .onChange(of: self.transcriptionService.error) { _, error in
            guard self.privateProjection.isCurrent, let error, !error.isEmpty else { return }
            AccessibilityNotification.Announcement(AppLocalization.format("File transcription failed. %@", error)).post()
        }
        .alert("Delete transcript?", isPresented: Binding(
            get: { self.privateProjection.pendingDeleteEntry != nil },
            set: { if !$0 { self.privateProjection.pendingDeleteEntry = nil } }
        )) {
            Button("Cancel", role: .cancel) { self.privateProjection.pendingDeleteEntry = nil }
            Button("Delete", role: .destructive) {
                if self.privateProjection.isCurrent, let entry = self.privateProjection.pendingDeleteEntry {
                    self.fileHistoryStore.deleteEntry(id: entry.id)
                }
                self.privateProjection.pendingDeleteEntry = nil
            }
        } message: {
            Text("This deletes the saved transcript. Your original audio or video file is kept.")
        }
        .alert("Delete all transcripts?", isPresented: self.$privateProjection.showingClearConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Delete all", role: .destructive) {
                guard self.privateProjection.isCurrent else { return }
                self.fileHistoryStore.clearAll()
            }
        } message: {
            Text("All saved file transcripts will be permanently deleted. Original files are kept.")
        }
        .onAppear {
            guard self.privateProjection.isCurrent else { return }
            if self.privateProjection.selectedFileURL == nil, self.transcriptionService.result == nil {
                self.privateProjection.selectedFileURL = self.transcriptionService.currentFileURL
            }
        }
    }

    private var pageAnimation: Animation? {
        FluidPageLayout.detailAnimation(reduceMotion: self.reduceMotion)
    }

    private func openTranscript(id: UUID) {
        guard self.privateProjection.isCurrent else { return }
        self.fileHistoryStore.selectedEntryID = id
        self.openTranscriptID = id
    }

    private func newTranscript() {
        self.openTranscriptID = nil
        self.privateProjection.showingFilePicker = true
    }

    private func activityConflictCard(activity: ASRExclusiveActivity) -> some View {
        Label(
            AppLocalization.format("File transcription is paused while %@ is active.", AppLocalization.text(activity.displayName)),
            systemImage: activity == .meeting ? "person.2.wave.2.fill" : "waveform.badge.mic"
        )
        .font(self.theme.typography.bodySmall)
        .foregroundStyle(self.theme.palette.secondaryText)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(
            RoundedRectangle(cornerRadius: self.theme.metrics.corners.lg, style: .continuous)
                .fill(self.theme.palette.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: self.theme.metrics.corners.lg, style: .continuous)
                        .stroke(self.theme.palette.cardBorder.opacity(0.45), lineWidth: 1)
                )
        )
        .accessibilityLabel(
            AppLocalization.format("File transcription unavailable. Wait for the active %@ to finish.", AppLocalization.text(activity.displayName))
        )
    }

    // MARK: - File Selection Card

    private var fileSelectionCard: some View {
        VStack(spacing: 16) {
            if let fileURL = self.privateProjection.selectedFileURL {
                VStack(spacing: self.theme.metrics.spacing.md) {
                    HStack(spacing: self.theme.metrics.spacing.md) {
                        Image(systemName: self.selectedFileIsVideo ? "film" : "waveform")
                            .foregroundStyle(self.theme.palette.secondaryText)
                        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
                            Text(fileURL.lastPathComponent)
                                .font(self.theme.typography.bodySmallStrong)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(AppLocalization.text(self.selectedFileIsVideo ? "Video file" : "Audio file"))
                                .font(self.theme.typography.caption)
                                .foregroundStyle(self.theme.palette.secondaryText)
                        }
                        Spacer(minLength: self.theme.metrics.spacing.sm)
                        FluidGlassControlGroup {
                            HStack(spacing: self.theme.metrics.spacing.sm) {
                                Button {
                                    guard self.privateProjection.isCurrent else { return }
                                    self.privateProjection.selectedFileURL = nil
                                    self.transcriptionService.reset()
                                } label: {
                                    Image(systemName: "xmark")
                                }
                                .meetingGlassAction(circular: true)
                                .disabled(self.transcriptionService.isTranscribing)
                                .accessibilityLabel("Remove selected file")
                                .help("Remove file")
                                Button {
                                    self.privateProjection.performTranscription { await self.transcribeFile() }
                                } label: {
                                    Label(AppLocalization.text(self.transcriptionService.isTranscribing ? "Transcribing…" : "Transcribe"), systemImage: "waveform")
                                }
                                .meetingGlassAction(prominent: true)
                                .disabled(self.transcriptionService.isTranscribing || self.conflictingActivity != nil)
                                .help(AppLocalization.text(self.conflictingActivity != nil ? "Wait for the active transcription to finish" : "Transcribe the selected file"))
                            }
                        }
                        .fixedSize()
                    }
                    if SpeakerDiarizationService.isSupported {
                        Divider()
                        HStack(spacing: self.theme.metrics.spacing.md) {
                            Toggle("Label speakers", isOn: self.$settings.fileTranscriptionSpeakerLabelsEnabled)
                                .fluidSwitch()
                                .help("Identify who said what. Speaker models download on first use.")
                            Spacer(minLength: 0)
                            if self.settings.fileTranscriptionSpeakerLabelsEnabled {
                                Text("Speakers")
                                    .foregroundStyle(self.theme.palette.secondaryText)
                                FluidDropdownPicker(
                                    "Number of speakers",
                                    selectedTitle: self.settings.fileTranscriptionExpectedSpeakerCount == 0 ? AppLocalization.text("Auto") : String(self.settings.fileTranscriptionExpectedSpeakerCount),
                                    selection: self.$settings.fileTranscriptionExpectedSpeakerCount
                                ) {
                                    Text("Auto").tag(0)
                                    ForEach(2...8, id: \.self) { count in
                                        Text("\(count)").tag(count)
                                    }
                                }
                                .fluidDropdownStyle()
                                .frame(width: 90)
                            }
                        }
                        .font(self.theme.typography.bodySmall)
                        .disabled(self.transcriptionService.isTranscribing)
                    }
                    Text("Text from a file is kept as recognized: filler words are not removed, and saved replacements and spoken punctuation are not applied.")
                        .font(self.theme.typography.caption)
                        .foregroundStyle(self.theme.palette.secondaryText)
                }
                .padding(self.theme.metrics.spacing.lg)
                .background(self.theme.palette.cardBackground, in: RoundedRectangle(cornerRadius: self.theme.metrics.corners.md))
            } else {
                Button { self.privateProjection.showingFilePicker = true } label: {
                    VStack(spacing: self.theme.metrics.spacing.xs) {
                        HStack(spacing: self.theme.metrics.spacing.sm) {
                            Image(systemName: "arrow.up.doc")
                                .foregroundStyle(self.theme.palette.secondaryText)
                            Text(AppLocalization.text(self.privateProjection.isDropTargeted ? "Drop to transcribe" : "Drop audio or video to transcribe"))
                        }
                        .font(self.theme.typography.bodySmall)
                        Text("or choose a file")
                            .font(self.theme.typography.caption)
                            .foregroundStyle(self.theme.palette.secondaryText)
                    }
                    .multilineTextAlignment(.center)
                    .padding(self.theme.metrics.spacing.lg)
                    .frame(maxWidth: .infinity, minHeight: 88)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut("n", modifiers: .command)
                .background(self.theme.palette.cardBackground, in: RoundedRectangle(cornerRadius: self.theme.metrics.corners.md))
                .overlay {
                    RoundedRectangle(cornerRadius: self.theme.metrics.corners.md)
                        .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                        .foregroundStyle(self.theme.palette.secondaryText.opacity(self.privateProjection.isDropTargeted ? 0.7 : 0.2))
                        .allowsHitTesting(false)
                }
                .accessibilityLabel("Drop audio or video to transcribe, or choose a file")
                .help(AppLocalization.text(FileTranscriptionService.supportedFormatsDescription))
                .onDrop(of: [.fileURL], isTargeted: self.$privateProjection.isDropTargeted) { providers in
                    self.handleDrop(providers: providers)
                }
            }
        }
    }

    // MARK: - Progress Card

    private var progressCard: some View {
        VStack(spacing: 16) {
            ProgressView(value: self.transcriptionService.progress)
                .progressViewStyle(.linear)

            HStack {
                ProgressView()
                    .controlSize(.small)
                    .fixedSize()

                Text(self.transcriptionService.status.text(language: PichiInterfaceLanguage(rawValue: self.interfaceLocale.identifier) ?? .russian))
                    .font(self.theme.typography.bodySmall)
                    .foregroundColor(self.theme.palette.secondaryText)
            }
        }
        .padding()
        .background(
            RoundedRectangle(cornerRadius: self.theme.metrics.corners.lg, style: .continuous)
                .fill(self.theme.palette.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: self.theme.metrics.corners.lg, style: .continuous)
                        .stroke(self.theme.palette.cardBorder.opacity(0.45), lineWidth: 1)
                )
        )
    }

    // MARK: - Transcript Home

    private var transcriptHome: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.lg) {
                HStack(alignment: .firstTextBaseline, spacing: self.theme.metrics.spacing.sm) {
                    MeetingDocumentTitle(title: AppLocalization.text("Transcripts"))
                    Text("\(self.fileHistoryStore.entries.count)")
                        .font(self.theme.typography.badge)
                        .foregroundStyle(self.theme.palette.secondaryText)
                    Spacer()
                    Button("Delete all", systemImage: "trash", role: .destructive) {
                        self.privateProjection.showingClearConfirmation = true
                    }
                    .font(self.theme.typography.bodySmall)
                    .buttonStyle(.plain)
                    .foregroundStyle(self.theme.palette.secondaryText)
                    .padding(self.theme.metrics.spacing.sm)
                    .meetingHoverFeedback()
                    .disabled(self.fileHistoryStore.entries.isEmpty)
                }
                self.fileSelectionCard
                if let activity = self.conflictingActivity {
                    self.activityConflictCard(activity: activity)
                }
                if self.transcriptionService.isTranscribing {
                    self.progressCard
                }
                if let error = self.transcriptionService.error {
                    self.errorCard(error: error)
                }
                if let message = self.privateProjection.dropErrorMessage {
                    self.dropErrorCard(message: message)
                }
                HStack(spacing: self.theme.metrics.spacing.sm) {
                    Image(systemName: "magnifyingglass").foregroundStyle(self.theme.palette.secondaryText)
                    ThemeSearchField(title: "Search transcripts", text: self.$privateProjection.searchQuery)
                        .accessibilityLabel(AppLocalization.text("Search filenames and transcript text"))
                    if !self.privateProjection.searchQuery.isEmpty {
                        Button { self.privateProjection.searchQuery = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(self.theme.palette.secondaryText)
                        }
                        .buttonStyle(.plain)
                        .meetingHoverFeedback()
                        .accessibilityLabel("Clear transcript search")
                    }
                }
                .padding(self.theme.metrics.spacing.md)
                .fluidDropdownSurface()
                if !self.settings.saveTranscriptionHistory {
                    Text("History is off: new results are not saved")
                        .font(self.theme.typography.caption)
                        .foregroundStyle(self.theme.palette.secondaryText)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, FluidPageLayout.inset)
            .padding(.top, FluidPageLayout.inset)
            .padding(.bottom, self.theme.metrics.spacing.md)

            FileTranscriptionHomeList(
                sections: self.librarySections,
                previews: self.privateProjection.rowMetadata.mapValues(\.preview),
                isSearching: !self.privateProjection.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                onOpen: { self.openTranscript(id: $0.id) },
                onRename: { id, title in
                    guard self.privateProjection.isCurrent else { return }
                    self.fileHistoryStore.renameEntry(id: id, to: title)
                },
                onCopy: { self.copyToClipboard($0.text) },
                onExport: self.exportTranscript,
                onDelete: { entry in
                    guard self.privateProjection.isCurrent else { return }
                    self.privateProjection.pendingDeleteEntry = entry
                }
            )
        }
    }

    private func exportTranscript(_ entry: FileTranscriptionEntry, format: ExportFormat) {
        guard self.privateProjection.isCurrent else { return }
        do {
            self.privateProjection.exportDocument = try TranscriptionDocument(entry: entry, format: format)
            self.privateProjection.showingExportDialog = true
        } catch {
            DebugLogger.shared.error("Export failed: \(error)", source: "FileTranscriptionView")
            self.privateProjection.exportError = error.localizedDescription
        }
    }

    // MARK: - Transcript Document

    private func transcriptDetail(entry: FileTranscriptionEntry) -> some View {
        VStack(spacing: 0) {
            HStack {
                Button { self.openTranscriptID = nil } label: {
                    Label("All transcripts", systemImage: "chevron.left")
                }
                .meetingGlassAction()
                .keyboardShortcut("[", modifiers: .command)
                Spacer()
                if self.transcriptionService.isTranscribing {
                    ProgressView().controlSize(.small)
                    Text(self.transcriptionService.status.text(language: PichiInterfaceLanguage(rawValue: self.interfaceLocale.identifier) ?? .russian))
                        .font(self.theme.typography.caption)
                        .foregroundStyle(self.theme.palette.secondaryText)
                        .lineLimit(1)
                } else if let error = self.transcriptionService.error {
                    Button { self.openTranscriptID = nil } label: {
                        Label("Transcription failed", systemImage: "exclamationmark.triangle")
                    }
                    .meetingGlassAction(tone: self.theme.palette.warning)
                    .help(error)
                    .accessibilityHint("Return to the upload to view the error and try again")
                }
                Button(action: self.newTranscript) {
                    Label("New transcript", systemImage: "plus")
                }
                .meetingGlassAction()
                .disabled(self.transcriptionService.isTranscribing)
                .keyboardShortcut("n", modifiers: .command)
            }
            .padding(.horizontal, FluidPageLayout.inset)
            .padding(.vertical, 12)
            Divider()

            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.md) {
                    MeetingDocumentTitle(title: entry.displayTitle)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .editableTitle(entry.displayTitle, id: entry.id.uuidString) {
                            guard self.privateProjection.isCurrent else { return }
                            self.fileHistoryStore.renameEntry(id: entry.id, to: $0)
                        }
                    ViewThatFits(in: .horizontal) {
                        HStack {
                            self.transcriptMetadata(entry: entry)
                            Spacer()
                            self.transcriptActions(entry: entry)
                        }
                        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.md) {
                            self.transcriptMetadata(entry: entry)
                            self.transcriptActions(entry: entry)
                        }
                    }
                }
                .padding(self.theme.metrics.spacing.lg)
                Divider()
                if entry.speakerSegments.isEmpty {
                    if let notice = entry.speakerLabelingNotice {
                        self.speakerNotice(notice)
                            .padding(self.theme.metrics.spacing.lg)
                    }
                    self.transcriptText(entry.text, of: entry)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    TranscriptPage(inset: self.theme.metrics.spacing.lg) {
                        LazyVStack(alignment: .leading, spacing: self.theme.metrics.spacing.lg) {
                            if let notice = entry.speakerLabelingNotice {
                                self.speakerNotice(notice)
                            }
                            ForEach(entry.speakerSegments) { segment in
                                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
                                    HStack {
                                        Button {
                                            guard self.privateProjection.isCurrent else { return }
                                            self.speakerEditor = SpeakerEditorRequest(entry: entry, focusedSpeaker: segment.speaker)
                                        } label: {
                                            HStack(spacing: self.theme.metrics.spacing.xs) {
                                                Text(entry.speakerDisplayName(for: segment.speaker))
                                                Image(systemName: "pencil").imageScale(.small)
                                            }
                                            .foregroundStyle(self.theme.palette.accentText)
                                        }
                                        .buttonStyle(.plain)
                                        .meetingHoverFeedback(cornerRadius: self.theme.metrics.corners.sm)
                                        .help("Edit speaker name for every segment")
                                        .accessibilityLabel("Edit speaker name: \(entry.speakerDisplayName(for: segment.speaker))")
                                        Text(segment.timestampText).foregroundStyle(self.theme.palette.secondaryText)
                                        Spacer(minLength: self.theme.metrics.spacing.md)
                                        TranscriptCorrectionOffer(identity: self.textIdentity(of: entry, segmentID: segment.id),
                                                                  status: self.$correctionStatus, isAmongButtons: true)
                                            .frame(height: 0)
                                    }
                                    .font(self.theme.typography.captionStrong)
                                    self.transcriptText(segment.text, of: entry, segmentID: segment.id)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .font(self.theme.typography.body)
                        .textSelection(.enabled)
                        .lineSpacing(4)
                    }
                    .pageKeysReachItsEnds(lastRow: entry.speakerSegments.last?.id)
                    .frame(maxHeight: .infinity)
                    .scrolledToSearchedRow(entry.speakerSegments.map(\.id)) { entry.speakerSegments.map(\.text) }
                    .id(entry.id)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(.horizontal, FluidPageLayout.inset)
            .padding(.top, FluidPageLayout.inset)
            if self.privateProjection.audioEntryID == entry.id {
                HistoryInlineAudioView(playback: self.privateProjection.playback) { self.privateProjection.audioEntryID = nil }
            }
        }
        .background(self.theme.palette.contentBackground)
    }

    private func textIdentity(of entry: FileTranscriptionEntry, segmentID: String?) -> String { "\(entry.id):\(segmentID ?? "")" }

    /// Pichi: the whole transcript, or one speaker's part of it, corrected in place as in history and meetings.
    private func transcriptText(_ text: String, of entry: FileTranscriptionEntry, segmentID: String? = nil) -> some View {
        CorrectableTranscriptText(
            text: text, identity: self.textIdentity(of: entry, segmentID: segmentID), documentID: segmentID == nil ? entry.id : nil,
            lineSpacing: 4, sound: self.sound(of: entry, segmentID: segmentID),
            status: self.$correctionStatus, showsOffer: segmentID == nil
        ) { edit, replacement in
            do {
                let corrected = try MeetingTranscriptTextCorrection.text(for: edit, replacement: replacement)
                let isStored = self.privateProjection.isCurrent && self.fileHistoryStore.correctText(
                    entryID: entry.id, segmentID: segmentID, from: edit.sourceText, to: corrected)
                return isStored ? nil : AppLocalization.text("This transcription changed. Select the word again.")
            } catch {
                return error.localizedDescription
            }
        }
    }

    /// A click on a word plays the transcribed file from there, while it can still be found.
    private func sound(of entry: FileTranscriptionEntry, segmentID: String?) -> TranscriptSound? {
        guard self.privateProjection.canPlaySource else { return nil }
        return TranscriptSound(
            self.privateProjection.playback, times: { entry.times(ofSegment: segmentID) },
            isOpen: { self.privateProjection.audioEntryID == entry.id },
            open: { self.privateProjection.openSource() }, close: { self.privateProjection.audioEntryID = nil }
        )
    }

    private func transcriptMetadata(entry: FileTranscriptionEntry) -> some View {
        HStack(spacing: self.theme.metrics.spacing.md) {
            Text(self.privateProjection.rowMetadata[entry.id]?.fullDate ?? "")
            Label(Duration.seconds(entry.duration).formatted(.time(pattern: .hourMinuteSecond)), systemImage: "clock")
            if !entry.speakerSegments.isEmpty {
                Image(systemName: "person.2")
                    .accessibilityLabel("Speaker labels")
                    .help("Speaker labels")
            }
            if let origin = entry.requestedBy {
                Label(AppLocalization.format("Transcribed by: %@", origin.title), systemImage: origin.symbol)
            }
            if entry.isSessionOnly {
                Label("Not saved: gone after you quit", systemImage: "clock.badge.xmark")
            }
        }
        .font(self.theme.typography.caption)
        .foregroundStyle(self.theme.palette.secondaryText)
    }

    private func transcriptActions(entry: FileTranscriptionEntry) -> some View {
        FluidGlassControlGroup {
            HStack(spacing: self.theme.metrics.spacing.sm) {
                if !entry.speakerSegments.isEmpty {
                    Button {
                        guard self.privateProjection.isCurrent else { return }
                        self.speakerEditor = SpeakerEditorRequest(entry: entry, focusedSpeaker: nil)
                    } label: {
                        Label("Edit speakers", systemImage: "person.2")
                    }
                    .meetingGlassAction()
                }
                Button { self.copyToClipboard(entry.text) } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                .meetingGlassAction()
                Menu {
                    ForEach(ExportFormat.allCases, id: \.self) { format in
                        Button(AppLocalization.text(format.rawValue)) { self.exportTranscript(entry, format: format) }
                    }
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .fluidGlassMenuAction()
                Menu {
                    Button("Delete transcript…", systemImage: "trash", role: .destructive) {
                        guard self.privateProjection.isCurrent else { return }
                        self.privateProjection.pendingDeleteEntry = entry
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuIndicator(.hidden)
                .meetingGlassAction(circular: true)
                .accessibilityLabel("Transcript actions")
            }
        }
        .fixedSize()
    }

    private func speakerNotice(_ notice: String) -> some View {
        Label(notice, systemImage: "exclamationmark.triangle")
            .font(self.theme.typography.caption)
            .foregroundStyle(self.theme.palette.secondaryText)
    }

    private func metadata(for entry: FileTranscriptionEntry) -> FileTranscriptionPrivateProjection.RowMetadata {
        return FileTranscriptionPrivateProjection.RowMetadata(
            preview: entry.previewText,
            fullDate: entry.timestamp.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(self.interfaceLocale))
        )
    }

    // MARK: - Error Card

    private func errorCard(error: String) -> some View {
        HStack {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(self.theme.palette.readableText(.red))

            Text(error)
                .font(self.theme.typography.bodySmall)

            Spacer()

            Button("Dismiss") {
                guard self.privateProjection.isCurrent else { return }
                self.transcriptionService.reset()
            }
            .fluidGlassAction()
        }
        .padding()
        .background(
            RoundedRectangle(cornerRadius: self.theme.metrics.corners.lg, style: .continuous)
                .fill(self.theme.palette.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: self.theme.metrics.corners.lg, style: .continuous)
                        .stroke(Color.red.opacity(0.4), lineWidth: 1)
                )
        )
    }

    // MARK: - Drop Error Card

    private func dropErrorCard(message: String) -> some View {
        HStack {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(self.theme.palette.readableText(.red))

            Text(message)
                .font(self.theme.typography.bodySmall)

            Spacer()

            Button("Dismiss") {
                self.privateProjection.dropErrorMessage = nil
            }
            .fluidGlassAction()
        }
        .padding()
        .background(
            RoundedRectangle(cornerRadius: self.theme.metrics.corners.lg, style: .continuous)
                .fill(self.theme.palette.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: self.theme.metrics.corners.lg, style: .continuous)
                        .stroke(Color.red.opacity(0.4), lineWidth: 1)
                )
        )
    }

    // MARK: - Helper Functions

    private static let supportedFileExtensions = FileTranscriptionService.supportedFileExtensions

    private static let dropErrorCopy = FileTranscriptionService.dropErrorCopy

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard self.privateProjection.isCurrent, let provider = providers.first else { return false }
        let request = FileTranscriptionDropRequest()
        self.privateProjection.performUIWork {
            let url = await request.load(provider)
            guard !Task.isCancelled, self.privateProjection.isCurrent, let url else { return }
            guard Self.supportedFileExtensions.contains(url.pathExtension.lowercased()) else {
                self.privateProjection.dropErrorMessage = AppLocalization.text(Self.dropErrorCopy)
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, self.privateProjection.isCurrent else { return }
                self.privateProjection.dropErrorMessage = nil
                return
            }
            self.privateProjection.selectedFileURL = url
            self.transcriptionService.reset()
            self.privateProjection.dropErrorMessage = nil
        }
        return true
    }

    private func transcribeFile() async {
        guard self.privateProjection.isCurrent, let fileURL = self.privateProjection.selectedFileURL else { return }

        do {
            _ = try await self.transcriptionService.transcribeFile(fileURL)
        } catch {
            guard self.privateProjection.isCurrent else { return }
            DebugLogger.shared.error("Transcription error: \(error)", source: "FileTranscriptionView")
        }
    }

    private func copyToClipboard(_ text: String) {
        guard self.privateProjection.isCurrent else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)

        withAnimation(self.reduceMotion ? nil : .easeOut(duration: 0.18)) {
            self.privateProjection.showingCopyConfirmation = true
        }

        self.privateProjection.performUIWork {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, self.privateProjection.isCurrent else { return }
            withAnimation(self.reduceMotion ? nil : .easeOut(duration: 0.18)) {
                self.privateProjection.showingCopyConfirmation = false
            }
        }
    }
}

// MARK: - Document for Export

nonisolated struct TranscriptionDocument: FileDocument {
    static var readableContentTypes: [UTType] {
        [.plainText, .json]
    }

    let format: FileTranscriptionView.ExportFormat
    let defaultFilename: String
    private let contents: Data
    private let profile = PrivateProfileStorage.current

    init(
        entry: FileTranscriptionEntry,
        format: FileTranscriptionView.ExportFormat
    ) throws {
        self.format = format
        self.defaultFilename = "\(entry.displayTitle)_transcript.\(format.fileExtension)"
        let result = entry.toTranscriptionResult()
        switch format {
        case .text: self.contents = result.textExportData
        case .json: self.contents = try result.jsonExportData()
        }
    }

    init(configuration: ReadConfiguration) throws {
        throw CocoaError(.fileReadUnknown)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        try self.fileWrapper()
    }

    /// The snapshot is already serialized; exporting owns no scratch files.
    /// The OS can retain a document after dismissing its sheet, so fence byte access too.
    func fileWrapper() throws -> FileWrapper {
        guard PrivateProfileStorage.acceptsNewWork, PrivateProfileStorage.isReadable(self.profile) else {
            throw CocoaError(.userCancelled)
        }
        return FileWrapper(regularFileWithContents: self.contents)
    }
}

// MARK: - Preview

#Preview {
    let asrService = ASRService()
    FileTranscriptionView(
        asrService: asrService,
        transcriptionService: FileTranscriptionService(asrService: asrService)
    )
    .frame(width: 700, height: 800)
}
