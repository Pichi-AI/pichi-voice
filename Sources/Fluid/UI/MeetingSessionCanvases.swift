import AppKit
import SwiftUI

struct MeetingRecordingCanvas: View {
    let session: MeetingSession
    let trackHealth: [MeetingAudioTrackKind: MeetingTrackHealth]
    let liveTranscript: MeetingLiveTranscriptSnapshot
    var pendingSpeech: MeetingPendingSpeechSnapshot = .empty
    var microphoneMuteState: MeetingMicrophoneMuteState = .notApplicable
    var isWaitingForCallMicrophone = false
    var onToggleMicrophone: (() -> Void)? = nil
    let isStopping: Bool
    var isPaused = false
    var onTogglePause: (() -> Void)? = nil
    let notes: MeetingNotesModel
    let onStop: () -> Void
    var onRename: ((String) -> Void)? = nil
    var calendarChoices: [MeetingCalendarEvent] = []
    var onChooseCalendarEvent: (MeetingCalendarEvent) -> Void = { _ in }
    var onDeclineCalendarEvent: () -> Void = {}
    var errorMessage: String? = nil
    /// The meeting last left on the Notes tab, so the next canvas for it can open on Notes too.
    var notesTabSessionID: Binding<MeetingSessionID?> = .constant(nil)

    @Environment(\.theme) private var theme
    @State private var liveSection: MeetingDocumentSection = .captions

    private var status: (title: String, symbol: String, spoken: String) {
        if self.isStopping { return ("Saving recording", "stop.circle.fill", "Meeting recording is stopping") }
        if self.isPaused { return ("Paused", "pause.circle.fill", "Meeting recording paused") }
        return ("Recording", "record.circle.fill", "Meeting recording in progress")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xl) {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let elapsed = MeetingTranscriptExporter.durationText(context.date.timeIntervalSince(self.session.startedAt))
                HStack(spacing: self.theme.metrics.spacing.md) {
                    Label(
                        AppLocalization.text(self.status.title),
                        systemImage: self.status.symbol
                    )
                    .font(self.theme.typography.captionStrong)
                    .foregroundStyle(self.isStopping || self.isPaused ? self.theme.look.text : self.theme.look.destructive)
                    Spacer(minLength: 0)
                    Text(elapsed)
                        .font(self.theme.typography.codeCaption)
                        .foregroundStyle(self.theme.palette.secondaryText)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(
                    AppLocalization.format("%@, %@ elapsed",
                        AppLocalization.text(self.status.spoken),
                        elapsed)
                )
            }

            if !self.session.isLocalContentConcealed {
                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
                    MeetingDocumentTitle(title: self.session.displayTitle)
                        .lineLimit(2)
                        .editableTitle(
                            self.session.displayTitle,
                            id: self.session.editableTitleID,
                            enabled: self.onRename != nil,
                            editorFont: .fluidSystem(.largeTitle, design: .serif).weight(.medium),
                            singleClickEnabled: true,
                            submitUnchanged: true,
                            onRename: { self.onRename?($0) }
                        )
                        .accessibilityIdentifier("meeting-recording-title")
                        .help(self.session.displayTitle)
                    Text(self.sourceSummary)
                        .font(self.theme.typography.caption)
                        .foregroundStyle(self.theme.palette.secondaryText)
                        .lineLimit(1)
                        .help(self.sourceSummary)
                    if let place = self.session.savedLocationLabel(language: AppLocalization.language) {
                        Text(verbatim: place)
                            .accessibilityLabel(place)
                            .font(self.theme.typography.caption)
                            .foregroundStyle(self.theme.palette.secondaryText)
                            .lineLimit(2)
                            .help(place)
                            .accessibilityIdentifier("meeting.recording.location")
                    }
                    if let event = self.session.calendarLink?.event {
                        MeetingInviteeLine(event: event)
                    }
                    if !self.isStopping {
                        MeetingCalendarChip(
                            link: self.session.calendarLink,
                            choices: self.calendarChoices,
                            onChoose: self.onChooseCalendarEvent,
                            onDecline: self.onDeclineCalendarEvent
                        )
                    }
                }
            }

            if let errorMessage, !errorMessage.isEmpty {
                FluidWarningLabel(errorMessage)
                    .accessibilityIdentifier("meeting-recording-action-error")
            }

            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.md) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: self.theme.metrics.spacing.xl) { self.sourceHealth }
                    VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) { self.sourceHealth }
                }
                if !self.session.isLocalContentConcealed {
                    MeetingWindowVideoStatusView(session: self.session.id)
                }
                FluidHairline()
            }

            if self.session.isLocalContentConcealed {
                // Pichi: a concealed recording shows neither its captions nor its notes on this Mac.
                MeetingLocalContentConcealmentView()
                    .frame(maxHeight: .infinity, alignment: .topLeading)
            } else {
                if let warning = self.session.microphoneEchoWarning {
                    MeetingAudioTranscriptNotice(
                        text: "Some audio may have an echo.",
                        detail: warning,
                        isSubtle: true
                    )
                }
                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.lg) {
                    MeetingDocumentTabs(selection: self.$liveSection, sections: [.captions, .notes])
                    if self.liveSection == .notes {
                        MeetingNotesPane(notes: self.notes, minHeight: 72, fillsHeight: true)
                            .accessibilityIdentifier("meeting-recording-notes")
                    } else {
                        MeetingLiveTranscriptCard(snapshot: self.liveTranscript, pendingSpeech: self.pendingSpeech, isPaused: self.isPaused)
                    }
                }
                // Only this area gives up height in short windows, so the header and Stop stay on screen.
                .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
                .clipped()
            }

            FluidHairline()
            FluidGlassControlGroup {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: self.theme.metrics.spacing.lg) {
                        self.recordingFooter
                        Spacer(minLength: 0)
                        self.recordingControls
                    }
                    VStack(alignment: .leading, spacing: self.theme.metrics.spacing.md) {
                        self.recordingFooter
                        HStack {
                            Spacer(minLength: 0)
                            self.recordingControls
                        }
                    }
                }
            }
        }
        .onAppear {
            if self.notesTabSessionID.wrappedValue == self.session.id { self.liveSection = .notes }
        }
        .onChange(of: self.liveSection) { _, section in
            self.notesTabSessionID.wrappedValue = section == .notes ? self.session.id : nil
        }
    }

    @ViewBuilder
    private var recordingFooter: some View {
        if let text = Self.recordingFooterText(isStopping: self.isStopping,
                                              speakerLabelsEnabled: self.session.speakerLabelsEnabled != false,
                                              processingMode: self.session.effectiveSpeakerProcessingMode) {
            Text(AppLocalization.text(text))
                .font(self.theme.typography.caption)
                .foregroundStyle(self.theme.palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// A recording without speaker labels promises none, whether or not it is recognized while recording.
    nonisolated static func recordingFooterText(
        isStopping: Bool, speakerLabelsEnabled: Bool, processingMode: MeetingSpeakerProcessingMode
    ) -> String? {
        if isStopping { return "Saving your recording before transcription begins." }
        guard speakerLabelsEnabled else { return nil }
        return processingMode == .streaming ? "Speaker labels appear after enough speech has been collected."
            : "Speaker labels are added after recording."
    }

    // The pill can be dismissed. The same pause button remains available on the recording page.
    @ViewBuilder private var recordingControls: some View {
        if let onTogglePause, !self.isStopping {
            MeetingPauseButton(isPaused: self.isPaused, toggle: onTogglePause)
        }
        self.stopButton
    }

    private var stopButton: some View {
        Button(action: self.onStop) {
            if self.isStopping {
                HStack(spacing: self.theme.metrics.spacing.sm) {
                    ProgressView().controlSize(.small)
                    Text("Saving recording…")
                }
            } else {
                Label("Stop & Transcribe", systemImage: "stop.fill")
            }
        }
        .fluidAction(.destructive)
        .disabled(self.isStopping)
    }

    @ViewBuilder
    private var sourceHealth: some View {
        if self.session.mode.capturesComputerAudio {
            MeetingTrackHealthRow(title: AppLocalization.text(self.session.effectiveApplicationAudioScope == .systemAudio ? "System audio" : "Meeting audio"), systemImage: "macwindow", kind: .applicationAudio, health: self.trackHealth[.applicationAudio] ?? .waiting, isPaused: self.isPaused)
        }
        MeetingTrackHealthRow(
            title: AppLocalization.text("Microphone"), systemImage: "mic", kind: .microphone,
            health: self.trackHealth[.microphone] ?? .waiting,
            isPaused: self.isPaused,
            microphoneMuteState: self.session.mode.capturesComputerAudio ? self.microphoneMuteState : .notApplicable,
            isWaitingForCallMicrophone: !self.isStopping && self.isWaitingForCallMicrophone,
            onToggleMicrophone: self.isStopping ? nil : self.onToggleMicrophone
        )
    }

    private var sourceSummary: String {
        let microphoneName = self.session.selectedMicrophone.displayName
        guard self.session.mode.capturesComputerAudio else { return microphoneName }
        let applicationName = self.session.captureSourceName
        return "\(applicationName) · \(microphoneName)"
    }
}

/// Live captions during recording only — rows identify capture source, not a person; the offline
/// diarization pipeline replaces this view's content entirely on completion.
private struct MeetingLiveTranscriptCard: View {
    let snapshot: MeetingLiveTranscriptSnapshot
    var pendingSpeech: MeetingPendingSpeechSnapshot = .empty
    let isPaused: Bool

    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.lg) {
            HStack {
                Text("Live transcript")
                    .font(self.theme.typography.sectionTitle)
                    .foregroundStyle(self.theme.palette.primaryText)
                Spacer()
                FluidGlassControlGroup {
                    Button {
                        MeetingRecordingPillController.shared.expand()
                    } label: {
                        Image(systemName: "captions.bubble")
                    }
                    .fluidAction(size: .icon)
                    .help("Show the live captions overlay")
                    .accessibilityLabel("Show live captions overlay")
                }
            }

            if let indicator = self.availabilityIndicator {
                FluidWarningLabel(indicator)
            }
            if self.snapshot.utterances.isEmpty && self.snapshot.partials.values.allSatisfy({ $0.text.isEmpty }) && self.pendingSpeech.tokens.isEmpty {
                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
                    Text(AppLocalization.text(self.isPaused ? "Paused" : self.availabilityIndicator == nil ? "Listening for conversation" : "Waiting for captions"))
                        .font(self.theme.typography.body)
                        .foregroundStyle(self.theme.palette.secondaryText)
                    Text(AppLocalization.text(self.isPaused ? "Paused. Nothing is transcribed." : "Your conversation will appear here as people speak."))
                        .font(self.theme.typography.caption)
                        .foregroundStyle(self.theme.palette.tertiaryText)
                }
                .padding(.top, self.theme.metrics.spacing.sm)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                self.scrollingBubbleList
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var availabilityIndicator: String? { self.snapshot.availabilityNotice }

    private var scrollingBubbleList: some View {
        MeetingLiveTranscriptScrollList(snapshot: self.snapshot, pending: self.pendingSpeech, documentStyle: true)
            .frame(minHeight: 0, maxHeight: .infinity)
    }
}

struct MeetingProcessingCanvas: View {
    let session: MeetingSession
    let stage: MeetingProcessingStage
    let notes: MeetingNotesModel
    var onRename: ((String) -> Void)? = nil

    @Environment(\.theme) private var theme

    private let stages: [MeetingProcessingStage] = [
        .saving,
        .identifyingSpeakers,
        .transcribing,
        .finalizing,
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xl) {
            HStack(spacing: self.theme.metrics.spacing.sm) {
                ProgressView()
                    .controlSize(.small)
                    .fixedSize()
                Text("Preparing your transcript")
                    .font(self.theme.typography.captionStrong)
                    .foregroundStyle(self.theme.palette.secondaryText)
            }

            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
                if !self.session.isLocalContentConcealed {
                    MeetingDocumentTitle(title: self.session.displayTitle)
                        .editableTitle(
                            self.session.displayTitle,
                            id: self.session.editableTitleID,
                            enabled: self.onRename != nil,
                            editorFont: .fluidSystem(.largeTitle, design: .serif).weight(.medium),
                            singleClickEnabled: true,
                            onRename: { self.onRename?($0) }
                        )
                        .accessibilityIdentifier("meeting-processing-title")
                    if let place = self.session.savedLocationLabel(language: AppLocalization.language) {
                        Text(verbatim: place)
                            .accessibilityLabel(place)
                            .font(self.theme.typography.caption)
                            .foregroundStyle(self.theme.palette.secondaryText)
                            .lineLimit(2)
                            .help(place)
                            .accessibilityIdentifier("meeting.processing.location")
                    }
                }
                Text("You can close this window. Processing continues on this Mac.")
                    .font(self.theme.typography.bodySmall)
                    .foregroundStyle(self.theme.palette.secondaryText)
            }

            FluidHairline()
            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xxl) {
                ForEach(Array(self.stages.enumerated()), id: \.element) { index, stage in
                    HStack(spacing: self.theme.metrics.spacing.md) {
                        Image(systemName: self.icon(for: stage, index: index))
                            .foregroundStyle(self.color(for: stage, index: index))
                            .font(self.theme.typography.sectionTitle)
                            .frame(width: 24)
                        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
                            Text(Self.title(for: stage))
                                .font(self.theme.typography.bodyStrong)
                                .foregroundStyle(
                                    self.stage != .completed && index > self.activeIndex
                                        ? self.theme.palette.secondaryText : self.theme.palette.primaryText
                                )
                            if stage == self.stage {
                                Text(Self.detail(for: stage))
                                    .font(self.theme.typography.caption)
                                    .foregroundStyle(self.theme.palette.secondaryText)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer()
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(Self.title(for: stage)), \(self.accessibilityStatus(for: stage, index: index))")
                }
            }
            .padding(.vertical, self.theme.metrics.spacing.sm)

            // Pichi: a concealed meeting keeps its notes off screen, like its title and transcript.
            if !self.session.isLocalContentConcealed {
                MeetingNotesSection(notes: self.notes)
                    .accessibilityIdentifier("meeting-processing-notes")
            }
            if let savedTranscript = MeetingRecoveryTranscript(session: self.session) {
                savedTranscript
            }
        }
    }

    private var activeIndex: Int {
        self.stages.firstIndex(of: self.stage) ?? 0
    }

    private func icon(for stage: MeetingProcessingStage, index: Int) -> String {
        if self.stage == .completed || index < self.activeIndex { return "checkmark.circle.fill" }
        if stage == self.stage { return "circle.dotted" }
        return "circle"
    }

    private func color(for stage: MeetingProcessingStage, index: Int) -> Color {
        if self.stage == .completed || index < self.activeIndex { return self.theme.palette.success }
        if stage == self.stage { return self.theme.palette.accent }
        return self.theme.palette.tertiaryText
    }

    private func accessibilityStatus(for stage: MeetingProcessingStage, index: Int) -> String {
        if self.stage == .completed || index < self.activeIndex { return AppLocalization.text("complete") }
        if stage == self.stage { return AppLocalization.text("in progress") }
        return AppLocalization.text("waiting")
    }

    static func title(for stage: MeetingProcessingStage) -> String {
        switch stage {
        case .pending: return AppLocalization.text("Waiting")
        case .saving: return AppLocalization.text("Saving")
        case .identifyingSpeakers: return AppLocalization.text("Identifying speakers")
        case .transcribing: return AppLocalization.text("Transcribing")
        case .finalizing: return AppLocalization.text("Finalizing")
        case .completed: return AppLocalization.text("Complete")
        }
    }

    private static func detail(for stage: MeetingProcessingStage) -> String {
        switch stage {
        case .pending: AppLocalization.text("Your recording is waiting to be processed.")
        case .saving: AppLocalization.text("Finishing and saving the captured audio.")
        case .identifyingSpeakers: AppLocalization.text("Finding the different voices in your meeting.")
        case .transcribing: AppLocalization.text("Turning your conversation into text.")
        case .finalizing: AppLocalization.text("Putting the transcript and speaker labels together.")
        case .completed: AppLocalization.text("Your transcript is ready.")
        }
    }
}

/// The notes editor and its save error. Without `fillsHeight` it has a fixed height, so inside a
/// ScrollView it scrolls internally instead of growing the page.
private struct MeetingNotesPane: View {
    @ObservedObject var notes: MeetingNotesModel
    let minHeight: CGFloat
    var fillsHeight = false

    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
            MeetingMarkdownEditor(text: self.$notes.text, documentID: self.notes.sessionID)
                .frame(minHeight: self.minHeight, idealHeight: self.minHeight, maxHeight: self.fillsHeight ? .infinity : self.minHeight)
                .background(DictationTextTarget())
            if let saveError = self.notes.saveError {
                FluidWarningLabel(saveError)
            }
        }
    }
}

/// A labelled, fixed-height notes editor for canvases that scroll.
struct MeetingNotesSection: View {
    let notes: MeetingNotesModel

    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
            Text("Notes")
                .font(self.theme.typography.captionStrong)
                .foregroundStyle(self.theme.palette.secondaryText)
                .accessibilityAddTraits(.isHeader)
            MeetingNotesPane(notes: self.notes, minHeight: 200)
        }
    }
}

/// Observes the notes so typing re-renders only this button, not the whole result canvas.
private struct MeetingNotesCopyButton: View {
    @ObservedObject var notes: MeetingNotesModel

    var body: some View {
        FluidCopyButton(help: "Copy notes", title: "Copy") { ClipboardService.copyToClipboard(self.notes.text) }
            .disabled(MeetingSession.normalizedNotes(self.notes.text) == nil)
    }
}

/// Escape also dismisses: viewing a past meeting is a detail view, not a mode.
private struct MeetingCloseTranscriptButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: self.action) {
            MeetingDocumentActionLabel(title: AppLocalization.text("Close"), symbol: "xmark")
        }
        .fluidAction()
        .keyboardShortcut(.cancelAction)
        .help("Close this transcript")
        .accessibilityLabel("Close transcript")
    }
}

/// The same label box gives Button and Menu identical native control geometry.
private struct MeetingDocumentActionLabel: View {
    let title: String
    var symbol: String? = nil
    var disclosure = false
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: self.theme.metrics.spacing.sm) {
            if let symbol {
                Image(systemName: symbol).frame(width: 14, height: 14)
            }
            Text(self.title)
            if self.disclosure {
                Image(systemName: "chevron.down")
                    .font(self.theme.typography.captionSmall)
                    .frame(width: 10, height: 14)
            }
        }
        .font(self.theme.typography.bodySmallStrong)
        .frame(height: 20)
        .contentShape(Rectangle())
    }
}

private extension View {
    /// Pichi: grouped again, a paragraph can land on another page. With an open field it would lose its draft there, so
    /// that waits for the field. The words and the names on the page are the latest meanwhile.
    /// A meeting that was searched for opens on the page of the words that were found.
    func loadMeetingTranscript(_ session: MeetingSession,
                               source: MeetingTranscriptExporter.ReadingInput, isEditing: Bool = false,
                               search: TranscriptSearch? = nil, page: Binding<Int> = .constant(0),
                               into projection: Binding<MeetingResultTranscriptProjection?>) -> some View {
        self.task(id: isEditing ? nil : source) {
            guard !isEditing, !session.needsTranscript, projection.wrappedValue?.source != source else { return }
            if projection.wrappedValue?.isVersion(of: source) != true { projection.wrappedValue = nil }
            do {
                let rows = try await MeetingResultTranscriptProjection.make(for: session)
                try Task.checkCancellation()
                if let found = search?.firstPart(of: rows.pageTexts) { page.wrappedValue = found }
                projection.wrappedValue = rows
            } catch {
                // A cancelled reader must not clear the replacement session's projection.
            }
        }
    }
}

struct MeetingResultCanvas: View {
    let session: MeetingSession
    let isQuiescent: Bool
    let canUndo: Bool
    let notes: MeetingNotesModel
    /// Renaming has its own availability; it never waits for transcription or model handback.
    var canRename: Bool? = nil
    /// Transcript edits, speakers and undo wait only for work on this meeting.
    var canEdit: Bool? = nil
    /// Transcribing again waits its turn when another meeting is being finished.
    var canRetranscribe: Bool? = nil
    /// A queued transcription will replace this text, so corrections wait for it.
    var isWaiting = false
    @State private var showsProbableEchoes = false
    @State private var transcriptPage = 0
    @StateObject private var playback = MeetingSegmentPlayback()
    @State private var videoSessionID: UUID?
    @StateObject private var videoDeletion = MeetingVideoDeletionModel()
    @StateObject private var listening = MeetingTranscriptListening()
    let onCopyTranscript: (MeetingSession, Bool) -> Bool
    let onExportTranscript: (MeetingSession, MeetingTranscriptExportFormat, Bool) -> Void
    let onReassignSegments: ([MeetingTranscriptSegmentID], SessionSpeakerID) -> Void
    /// Pichi: a turn is stored word by word, so a correction and a new speaker's name cover several segments.
    /// The participant is the one the corrected turn is shown under.
    var onEditTranscriptSegments: ([MeetingTranscriptTextEdit], SessionSpeakerID?) async -> String? = { _, _ in
        AppLocalization.text("Transcript editing is unavailable.")
    }
    /// Pichi: tells of refused words that no field on the page has any more.
    var onLoseDraft: (String) -> Void = { _ in }
    let onNameUnknownSegment: ([MeetingTranscriptSegmentID], String) -> Void
    let onUndo: () async -> Bool
    let onRenameSession: (String) -> Void
    /// Nil where this macOS has no on-device model.
    var onAutoGenerateTitle: (() -> Void)? = nil
    var isGeneratingTitle = false
    var onRetranscribe: ((String) -> Void)? = nil
    let onAssignSpeakers: (MeetingSpeakerEdits) async -> String?
    let onClose: (() -> Void)?
    var summaryASRService: ASRService? = nil
    var isRetranscribing = false

    /// Opens FluidMeet settings on Integrations, so adding an agent is one step from any meeting.
    var onOpenIntegrations: (() -> Void)? = nil
    var onSetLocalUserSpeaker: ((SessionSpeakerID?) -> Void)? = nil
    var resumesSummary = false
    var resumesNotes = false

    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.locale) private var locale
    @Environment(\.undoManager) private var undoManager
    @Environment(\.transcriptSearch) private var transcriptSearch
    @StateObject private var correctionUndo = MeetingCorrectionUndoRegistration()
    /// The paragraph with an open field. The field itself holds the draft.
    @State private var editedParagraphID: MeetingTranscriptSegmentID?
    @State private var correctionStatus: TranscriptCorrectionStatus?
    @State private var readingProjection: MeetingResultTranscriptProjection?
    @State private var pendingUnknownSegmentIDs: [MeetingTranscriptSegmentID] = []
    @State private var pendingUnknownSpeakerName = ""
    @State private var pichiShare: RecordingSharePresentation?
    @State private var isRenamingSession = false
    @State private var pendingRenameSessionText = ""
    @State private var isChoosingRetranscriptionLanguage = false
    @State private var retranscriptionLanguageCode = ""
    @State private var isShowingAssignSpeakers = false
    @State private var assignSpeakersFocus: SessionSpeakerID?
    @State private var documentSection: MeetingDocumentSection = .transcript
    @ObservedObject private var appServices = AppServices.shared

    /// A meeting whose summary is being written opens on it. From there every section is free to read.
    static func visibleDocumentSection(selected: MeetingDocumentSection, sessionID: MeetingSessionID,
                                       activeSummarySessionID: MeetingSessionID?) -> MeetingDocumentSection {
        activeSummarySessionID == sessionID ? .summary : selected
    }

    @State private var isTitleScrolledOff = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Naming is reached by clicking a speaker's name, so the sheet opens on the one clicked.
    private func presentAssignSpeakers(focusing speakerID: SessionSpeakerID?) {
        guard self.isEditEnabled, !self.session.readableSpeakers.isEmpty else { return }
        self.assignSpeakersFocus = speakerID
        self.isShowingAssignSpeakers = true
    }

    private func chipTint(for speaker: MeetingSessionSpeaker) -> Color? {
        self.speakerTints[speaker.id]
    }

    private var speakerTints: [SessionSpeakerID: Color] {
        MeetingSpeakerPalette.tintIndices(for: self.session.speakers).mapValues { index in
            MeetingSpeakerPalette.labelColor(forSpeakerIndex: index, theme: self.theme, colorScheme: self.colorScheme)
        }
    }

    private var canPlayAudio: Bool {
        self.session.retention.audioDeletedAt == nil && self.session.hasFinalizedAudio && self.isAvailable
    }

    private var hasEchoSegments: Bool {
        self.session.transcriptSegments.contains(where: \.isEcho)
    }

    private func nameUnknownSpeaker(of row: MeetingResultTranscriptProjection.Row) {
        guard self.isEditEnabled else { return }
        self.playback.stop()
        self.pendingUnknownSegmentIDs = row.memberIDs
        self.pendingUnknownSpeakerName = ""
    }

    var body: some View {
        let readingInput = MeetingTranscriptExporter.ReadingInput(self.session)
        let latest = self.readingProjection?.latest(for: self.session, readingInput, includeEchoes: self.showsProbableEchoes)
        let reading = latest?.document
        let pageCount = reading?.pages.count ?? 0
        let navigation = reading.map {
            MeetingResultTranscriptProjection.Document.Navigation(
                requested: self.transcriptPage, document: $0, editing: self.editedParagraphID)
        } ?? .init(requested: 0, pageCount: 0, isEditing: false)
        // While the reader is rebuilt nothing says where the draft will land, so keep it safe.
        let protectsDraft = self.editedParagraphID != nil && (reading == nil || navigation.isEditing)
        let pageIndex = navigation.index
        let readableSpeakers = latest?.speakers ?? []
        let activeSpeakers = readableSpeakers.filter { reading?.participantIDs.contains($0.id) == true }
        // Pichi: the light on the word being said and the page follow the voice through the same document.
        let _ = self.listening.show(reading, page: pageIndex, isEditing: self.editedParagraphID != nil, playing: self.playback)
        // One scroller preserves a readable document at short window heights.
        let scroller = TranscriptPage {
            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xxl) {
                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xl) {
                    self.documentHeader(hasText: pageCount > 0, protectsDraft: protectsDraft)
                        .onGeometryChange(for: Bool.self) { $0.frame(in: .scrollView).maxY < 0 } action: { self.isTitleScrolledOff = $0 }
                    MeetingDocumentTabs(selection: self.$documentSection)
                    if [self.videoSessionID, self.videoDeletion.videoSessionID].contains(self.session.id) {
                        HStack(spacing: self.theme.metrics.spacing.md) {
                            if self.videoSessionID == self.session.id, self.canPlayAudio, self.playback.activeSegmentID == nil {
                                Button {
                                    self.playback.playWindowVideo(in: self.session, places: reading.map(MeetingTranscriptListening.places(of:)) ?? [])
                                } label: {
                                    Label("Play recording with video", systemImage: "play.rectangle")
                                }
                                .fluidAction()
                                .accessibilityIdentifier("meeting.video.play")
                            }
                            if self.videoSessionID == self.session.id { MeetingVideoDownload(session: self.session) }
                            MeetingVideoDeletion(session: self.session, model: self.videoDeletion).disabled(!self.isAvailable || self.isWaiting)
                        }
                    }
                }
                .modifier(MeetingVideoDeletionAlerts(model: self.videoDeletion))
                .task(id: MeetingVideoDeletionModel.Check(sessionID: self.session.id, attempts: self.videoDeletion.attempts)) {
                    let session = self.session, hasVideo = await self.playback.hasWindowVideo(in: session)
                    if !Task.isCancelled { self.videoSessionID = hasVideo ? session.id : nil }
                    await self.videoDeletion.check(session)
                }

                switch self.documentSection {
                case .summary where self.session.needsTranscript:
                    // A summary is compared with the transcript it was written from.
                    MeetingTranscriptReadingNotice()
                case .summary:
                    MeetingSummaryWorkflowView(session: self.session, asrService: self.summaryASRService,
                                               isQuiescent: self.isAvailable && MeetingSummaryActivityCoordinator.shared.selectionLock == nil)
                        .id(self.session.id)
                case .notes:
                    VStack(alignment: .trailing, spacing: self.theme.metrics.spacing.md) {
                        MeetingNotesCopyButton(notes: self.notes)
                        MeetingNotesPane(notes: self.notes, minHeight: 320)
                            .accessibilityIdentifier("meeting-result-notes")
                    }
                    .padding(.top, self.theme.metrics.spacing.sm)
                case .transcript, .captions:
                    if MeetingMissingSpeakersNotice.applies(to: self.session) {
                        MeetingMissingSpeakersNotice(identify: self.canRedoTranscript ? { self.chooseRedo() } : nil)
                    }
                    if let warning = self.session.microphoneEchoWarning {
                        MeetingAudioTranscriptNotice(
                            text: "Some audio may have an echo.",
                            detail: warning,
                            isSubtle: true
                        )
                    }
                    if self.session.hasIncompleteTranscriptCoverage {
                        MeetingAudioTranscriptNotice(text: "Some recorded audio was not transcribed.",
                            visibleDetail: MeetingTranscriptExporter.coverageDescription(in: self.session,
                                language: PichiInterfaceLanguage(rawValue: self.locale.identifier) ?? AppLocalization.language))
                    }
                    LazyVStack(alignment: .leading, spacing: self.theme.metrics.spacing.xxl, pinnedViews: [.sectionHeaders]) {
                        Section {
                            if !activeSpeakers.isEmpty, self.session.state == .completed,
                               let note = Self.speakerAccuracyNote(speakerCount: readableSpeakers.count, canPlayAudio: self.canPlayAudio)
                            {
                                self.speakerAccuracyNoteView(note, speakerCount: readableSpeakers.count)
                                    // Cancels the stack spacing so the note stays attached to the strip, as before pinning.
                                    .padding(.top, -self.theme.metrics.spacing.xxl)
                            }
                            if self.session.needsTranscript {
                                MeetingTranscriptReadingNotice()
                                    .padding(.vertical, self.theme.metrics.spacing.sm)
                            } else if reading == nil {
                                if let saved = MeetingStoredTranscriptRows(session: self.session) {
                                    saved
                                } else {
                                    ProgressView(AppLocalization.text("Preparing your transcript"))
                                        .padding(.vertical, self.theme.metrics.spacing.sm)
                                }
                            } else if pageCount == 0 {
                                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
                                    Text("No transcript text")
                                        .font(self.theme.typography.bodyStrong)
                                        .foregroundStyle(self.theme.palette.primaryText)
                                    Text(self.emptyTranscriptDescription)
                                        .font(self.theme.typography.body)
                                        .foregroundStyle(self.theme.palette.secondaryText)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .padding(.vertical, self.theme.metrics.spacing.sm)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            } else if let reading {
                                // Pichi: a page is bounded, so it is laid out whole and its height is exact, not estimated.
                                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xxl) {
                                    ForEach(reading.pages[pageIndex]) { entry in
                                        self.transcriptParagraph(entry, onPage: pageIndex, of: reading)
                                    }
                                }
                            }
                        } header: {
                            if pageCount > 0 {
                                Group {
                                    if activeSpeakers.isEmpty {
                                        self.copyTranscriptButton
                                            .frame(maxWidth: .infinity, alignment: .trailing)
                                    } else {
                                        self.speakerStrip(activeSpeakers, showsCompactTitle: self.isTitleScrolledOff)
                                    }
                                }
                                .padding(.vertical, self.theme.metrics.spacing.sm)
                                .background(self.theme.palette.contentBackground)
                                .overlay(alignment: .bottom) {
                                    Rectangle()
                                        .fill(self.theme.palette.separator)
                                        .frame(height: 1)
                                        .opacity(self.isTitleScrolledOff ? 1 : 0)
                                        .accessibilityHidden(true)
                                }
                                .animation(self.reduceMotion ? nil : .easeOut(duration: 0.15), value: self.isTitleScrolledOff)
                                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { self.listening.headerHeight = $0 }
                            }
                        }
                    }
                    .padding(.bottom, self.theme.metrics.spacing.xxl)
                }
            }
        }
        let document = VStack(spacing: 0) {
            scroller.id(pageIndex)
            if self.playback.activeSegmentID != nil || self.playback.errorMessage != nil, !self.isShowingAssignSpeakers {
                if let status = self.playback.windowVideo, let player = self.playback.player {
                    if status != .unavailable {
                        MeetingWindowVideoSurface(player: player).frame(minHeight: 110, idealHeight: 210, maxHeight: 270)
                            .accessibilityLabel("Meeting window video")
                    }
                    if status != .completed { Text(status.message).font(self.theme.typography.caption) }
                }
                self.playerBar
            }
            if self.documentSection == .transcript, pageCount > 1 {
                FluidHairline()
                HStack(spacing: self.theme.metrics.spacing.lg) {
                    Button(AppLocalization.text("Back")) {
                        if let previous = navigation.previous { self.listening.leave(); self.transcriptPage = previous }
                    }
                        .disabled(navigation.previous == nil)
                        .accessibilityIdentifier("meeting-transcript-page-back")
                    Text(verbatim: "\(pageIndex + 1) / \(pageCount)")
                        .font(self.theme.typography.codeCaption)
                        .accessibilityIdentifier("meeting-transcript-page-number")
                    Button(AppLocalization.text("Next")) {
                        if let next = navigation.next { self.listening.leave(); self.transcriptPage = next }
                    }
                        .disabled(navigation.next == nil)
                        .accessibilityIdentifier("meeting-transcript-page-next")
                }
                .padding(.vertical, self.theme.metrics.spacing.sm)
            }
        }
        // Separate the document and modifier chains to bound SwiftUI type checking.
        let lifecycle = document.id(self.session.id)
            .onAppear {
                self.listening.turn = { self.transcriptPage = $0 }
                self.refreshUndoRegistration()
            }
            .onDisappear {
                self.playback.stop()
                self.correctionUndo.detach()
                // Words that nobody confirmed wait here while the reader looks at another section.
                if self.editedParagraphID == nil { self.readingProjection = nil }
                self.correctionStatus = nil
            }
            .onChange(of: self.canRegisterUndo) { _, _ in self.refreshUndoRegistration() }
            .onChange(of: self.session.updatedAt) { _, _ in self.refreshUndoRegistration() }
            .onChange(of: self.undoManager) { _, _ in self.refreshUndoRegistration() }
            .onChange(of: self.showsProbableEchoes) { _, _ in self.transcriptPage = 0 }
            .onChange(of: self.session.id) { _, _ in
                self.transcriptPage = 0
                self.playback.stop()
                self.readingProjection = nil
                self.editedParagraphID = nil
                self.correctionStatus = nil
                self.refreshUndoRegistration()
            }
            .onChange(of: self.session.profileOwnership) { _, _ in
                self.transcriptPage = 0
                self.playback.stop()
                self.editedParagraphID = nil
                self.correctionStatus = nil
                self.pendingUnknownSegmentIDs = []
                self.isShowingAssignSpeakers = false
                self.isRenamingSession = false
            }
            .onChange(of: self.session.retention.audioDeletedAt) { _, _ in self.playback.stop() }
            .onChange(of: self.isAvailable) { _, value in if !value { self.playback.stop() } }
            .onReceive(MicrophoneUse.shared.begins) { _ = self.playback.setPaused(true) }
            .onChange(of: self.documentSection) { _, _ in
                self.playback.stop()
                // A summary generated right after typing must see the last keystrokes.
                self.notes.flush()
            }
            // The sheet plays samples through the same player; never leave a row player open behind or after it.
            .onChange(of: self.isShowingAssignSpeakers) { _, _ in self.playback.stop() }
            .onChange(of: self.showsProbableEchoes) { _, _ in self.playback.stop() }
            .onChange(of: readingInput) { _, _ in self.playback.stopIfReplaced(in: self.session) }
            .loadMeetingTranscript(self.session, source: readingInput, isEditing: self.editedParagraphID != nil,
                                   search: self.transcriptSearch, page: self.$transcriptPage, into: self.$readingProjection)
        lifecycle.alert(
            "Name Unknown Speaker",
            isPresented: Binding(
                get: { !self.pendingUnknownSegmentIDs.isEmpty },
                set: { if !$0 { self.pendingUnknownSegmentIDs = [] } }
            )
        ) {
            TextField("Speaker name", text: self.$pendingUnknownSpeakerName)
            Button("Cancel", role: .cancel) { self.pendingUnknownSegmentIDs = [] }
            Button("Save") {
                if !self.pendingUnknownSegmentIDs.isEmpty {
                    self.onNameUnknownSegment(self.pendingUnknownSegmentIDs, self.pendingUnknownSpeakerName)
                }
                self.pendingUnknownSegmentIDs = []
            }
        } message: {
            Text("This name applies only to this transcript turn.")
        }
        .alert("Rename Meeting", isPresented: self.$isRenamingSession) {
            // SwiftUI leaves the field of an alert empty from the second time on, unless the field is a new one.
            TextField("Meeting title", text: self.$pendingRenameSessionText)
                .id(self.isRenamingSession)
            Button("Cancel", role: .cancel) {}
            Button("Rename") { self.onRenameSession(self.pendingRenameSessionText) }
                .disabled(self.pendingRenameSessionText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: {
            Text("Enter a new title for this meeting.")
        }
        .fluidPopup(isPresented: self.$isChoosingRetranscriptionLanguage, size: .fitted) {
            MeetingRetranscriptionLanguageSheet(
                languages: MeetingRetranscriptionLanguage.choices,
                currentLanguageCode: self.session.languageCode,
                selection: self.$retranscriptionLanguageCode,
                isBusy: self.isRetranscribing,
                onCancel: { self.isChoosingRetranscriptionLanguage = false },
                onConfirm: {
                    let languageCode = self.retranscriptionLanguageCode
                    self.isChoosingRetranscriptionLanguage = false
                    self.onRetranscribe?(languageCode)
                }
            )
        }
        // Prevents an echo toggle left on for one meeting from leaking into the next.
        .onChange(of: self.session.id, initial: true) { _, _ in
            self.documentSection = Self.visibleDocumentSection(
                selected: self.resumesSummary ? .summary : self.resumesNotes ? .notes : .transcript,
                sessionID: self.session.id,
                activeSummarySessionID: self.isBeingSummarized ? self.session.id : nil
            )
            self.showsProbableEchoes = false
            self.isShowingAssignSpeakers = false
            self.isChoosingRetranscriptionLanguage = false
            self.pendingUnknownSegmentIDs = []
            self.isTitleScrolledOff = false
        }
        .fluidPopup(isPresented: self.$isShowingAssignSpeakers, size: .fitted, dismissesOnOutsideClick: false) {
            MeetingAssignSpeakersSheet(
                speakers: self.session.readableSpeakers,
                quotesBySpeaker: Dictionary(uniqueKeysWithValues: self.session.readableSpeakers.map {
                    ($0.id, MeetingAssignSpeakersQuoteSource.sampleQuotes(for: $0.id, in: self.session.transcriptSegments))
                }),
                audioPlayback: self.canPlayAudio ? (self.playback, self.session.id) : nil,
                tints: self.speakerTints,
                focusedSpeakerID: self.assignSpeakersFocus,
                session: self.session,
                onSave: self.onAssignSpeakers,
                onCancel: { self.isShowingAssignSpeakers = false }
            )
        }
    }

    /// Pichi: one player at the edge of the page, not below its paragraph. A long paragraph would hide it, and the text
    /// would jump when a click on a word of another paragraph closes it.
    private var playerBar: some View {
        TranscriptPlayerBar(isApproximate: self.playback.isApproximate, onClose: self.playback.stop) {
            if let errorMessage = self.playback.errorMessage {
                FluidWarningLabel(errorMessage)
            } else {
                MeetingSegmentAudioPlayer(playback: self.playback, isLoading: self.playback.isLoading, isOneLine: true)
            }
        }
    }

    private func transcriptParagraph(_ entry: MeetingResultTranscriptProjection.Document.Entry, onPage page: Int,
                                     of reading: MeetingResultTranscriptProjection.Document) -> some View {
        let row = reading.rows[entry.rowIndex]
        // An open field keeps its draft while the meeting is briefly busy; only saving waits.
        let isEditing = self.editedParagraphID == row.id
        let speaker = self.session.activeSpeakers.first { $0.id == row.presentation.participantID }
        let audioExpanded = !self.playback.hasEnded
            && self.playback.activeSegmentID.map(row.memberIDs.contains) == true
        return MeetingTranscriptSegmentRow(
            paragraph: row.paragraph, displayedText: entry.text,
            speakerName: MeetingTranscriptExporter.captionLabel(for: row.presentation,
                language: PichiInterfaceLanguage(rawValue: self.locale.identifier) ?? AppLocalization.language) ?? "",
            showsSpeakerLabel: row.paragraph.showsSpeakerLabel && row.presentation.hasReadableParticipant,
            isUnknownSpeaker: row.presentation.participantID == nil,
            speakerTint: row.presentation.participantID.flatMap { self.speakerTints[$0] },
            onRenameSpeakerTapped: {
                if let speaker { self.presentAssignSpeakers(focusing: speaker.id) }
                else { self.nameUnknownSpeaker(of: row) }
            },
            onNameUnknown: { self.nameUnknownSpeaker(of: row) },
            reassignTargets: self.session.activeSpeakers.filter { $0.id != row.presentation.participantID },
            isQuiescent: self.isEditEnabled,
            onReassign: { speakerID in self.onReassignSegments(row.memberIDs, speakerID) },
            canPlayAudio: self.canPlayAudio,
            isAudioExpanded: audioExpanded, playback: self.playback,
            onPlayAudio: { self.play(row, in: reading) },
            sound: self.canPlayAudio ? self.sound(of: row, in: reading, from: { reading.start(of: entry, onPage: page) }) : nil,
            light: MeetingSpokenLight(listening: self.listening, paragraph: row.paragraph, start: { reading.start(of: entry, onPage: page) }),
            isEditingText: isEditing,
            // One field at a time: a word of another paragraph waits highlighted until this one is stored.
            allowsEditing: self.isEditEnabled || self.editedParagraphID != nil,
            textIdentity: "\(self.session.editableTitleID):\(row.id):\(page)",
            teachesDictionary: self.session.piiRedactionEnabled != true,
            correctionStatus: self.$correctionStatus,
            onBeginEdit: {
                guard self.isEditEnabled, self.editedParagraphID == nil || isEditing else { return false }
                self.editedParagraphID = row.id
                return true
            },
            onEndEdit: { if self.editedParagraphID == row.id { self.editedParagraphID = nil } },
            onLoseDraft: self.onLoseDraft,
            onSaveText: { edit, replacement in
                do {
                    let edits = try MeetingTranscriptTextCorrection.edits(
                        in: row.paragraph, at: reading.start(of: entry, onPage: page), for: edit, replacement: replacement)
                    // The words are on the page already, so no other paragraph waits for them to be stored.
                    if self.editedParagraphID == row.id { self.editedParagraphID = nil }
                    let error = await self.onEditTranscriptSegments(edits, row.presentation.participantID)
                    // A refusal opens the field again with its draft.
                    if error != nil, self.editedParagraphID == nil { self.editedParagraphID = row.id }
                    return error
                } catch {
                    return error.localizedDescription
                }
            }
        )
        .accessibilityIdentifier("transcript.paragraph.\(row.id.uuidString)")
    }

    /// Pichi: `start` tells at which place of the paragraph the text on the page begins.
    private func sound(of row: MeetingResultTranscriptProjection.Row, in reading: MeetingResultTranscriptProjection.Document,
                       from start: @escaping () -> Int) -> TranscriptSound {
        TranscriptSound(
            play: { range in
                let word = NSRange(location: start() + range.location, length: range.length)
                guard let place = MeetingTranscriptTextCorrection.wordTimes(of: row.paragraph).place(of: word) else { return }
                // An estimate rather begins a few words too early than after the word.
                let start = place.isExact ? self.listening.words(of: row.paragraph).start(of: word) : nil
                self.play(row, in: reading, from: start ?? .init(position: place.seconds), isApproximate: !place.isExact)
            },
            setPaused: self.playback.setPaused,
            isPlayerOpen: { self.playback.activeSegmentID != nil },
            closePlayer: self.playback.stop,
            marksWords: true
        )
    }

    /// Pichi: the sound goes on through the paragraphs to the end of the recording, with all its voices. Where the whole
    /// recording cannot be played, the paragraph still plays by itself.
    private func play(_ row: MeetingResultTranscriptProjection.Row, in reading: MeetingResultTranscriptProjection.Document,
                      from start: MeetingSegmentPlaybackPlan.Start? = nil, isApproximate: Bool = false) {
        let trackID = row.paragraph.firstSegment.sourceTrackID
        if MeetingSegmentPlaybackPlan.hasWholeRecording(self.session, with: trackID) {
            self.playback.play(session: self.session, trackID: trackID, places: MeetingTranscriptListening.places(of: reading),
                               from: start ?? MeetingSpokenWords.start(of: row.paragraph), in: row.id, isApproximate: isApproximate)
        } else if let start {
            self.playback.play(session: self.session, segmentIDs: row.memberIDs, from: start.position, isApproximate: isApproximate)
        } else {
            self.playback.toggle(session: self.session, segmentIDs: row.memberIDs)
        }
    }

    /// Actions sit beside the title so the header has no empty corner above the tabs.
    private func documentHeader(hasText: Bool, protectsDraft: Bool) -> some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.md) {
            HStack(alignment: .firstTextBaseline, spacing: self.theme.metrics.spacing.lg) {
                MeetingDocumentTitle(title: self.session.displayTitle)
                    .editableTitle(
                        self.session.displayTitle,
                        id: self.session.editableTitleID,
                        enabled: self.isRenameEnabled,
                        editorFont: .fluidSystem(.largeTitle, design: .serif).weight(.medium),
                        singleClickEnabled: true,
                        menuAction: self.autoGenerateTitleAction,
                        onRename: self.onRenameSession
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                FluidGlassControlGroup {
                    self.moreMenu(hasText: hasText, protectsDraft: protectsDraft)
                }
                .fixedSize()
            }
            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
                self.meetingMetadata
                if let event = self.session.calendarLink?.event {
                    MeetingInviteeLine(event: event)
                }
            }
            if self.session.state != .completed { self.documentStatus }
        }
    }

    private var documentStatus: some View {
        Label(self.statusText, systemImage: self.statusIcon)
            .font(self.theme.typography.caption)
            .foregroundStyle(self.statusColor)
            .fixedSize()
    }

    /// Diarization stays dependable up to this many voices; beyond it, speakers merge or split.
    static let reliableSpeakerLimit = 8

    /// Uses the same count as the history row, so both places describe the same number.
    static func speakerAccuracyNote(speakerCount: Int, canPlayAudio: Bool = true) -> String? {
        guard speakerCount > 0 else { return nil }
        guard speakerCount > self.reliableSpeakerLimit else {
            return AppLocalization.text(canPlayAudio ? "Speaker labels are automatic. Name speakers above; use Edit on a paragraph to fix its text."
                : "Speaker labels are automatic. Name speakers above; double-click a paragraph to edit its text.")
        }
        return AppLocalization.format("%lld speakers found. Above %lld, labels are less reliable: one person may show up twice, or two people as one.", speakerCount, self.reliableSpeakerLimit)
    }

    private var canRedoTranscript: Bool {
        self.onRetranscribe != nil && (self.canRetranscribe ?? self.isQuiescent) && self.session.hasRetryableAudio && !self.isRetranscribing
    }

    private func chooseRedo() {
        self.retranscriptionLanguageCode = self.session.languageCode
        self.isChoosingRetranscriptionLanguage = true
    }

    private func speakerAccuracyNoteView(_ note: String, speakerCount: Int) -> some View {
        Label {
            Text(note).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: speakerCount > Self.reliableSpeakerLimit ? "exclamationmark.circle" : "info.circle")
        }
        .font(self.theme.typography.caption)
        .foregroundStyle(self.theme.palette.tertiaryText)
        .accessibilityElement(children: .combine)
    }

    private func speakerStrip(_ speakers: [MeetingSessionSpeaker], showsCompactTitle: Bool) -> some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
            HStack(spacing: self.theme.metrics.spacing.sm) {
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    // Collapses to zero width while hidden, so "Speakers" keeps its place; the row's height never changes.
                    HStack(alignment: .firstTextBaseline, spacing: self.theme.metrics.spacing.sm) {
                        Text(self.session.displayTitle)
                            .font(.system(.headline, design: .serif))
                            .foregroundStyle(self.theme.palette.primaryText)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Text("·")
                            .font(self.theme.typography.caption)
                            .foregroundStyle(self.theme.palette.tertiaryText)
                            .accessibilityHidden(true)
                    }
                    .padding(.trailing, self.theme.metrics.spacing.sm)
                    .frame(maxWidth: showsCompactTitle ? nil : 0, alignment: .leading)
                    .clipped()
                    .opacity(showsCompactTitle ? 1 : 0)
                    .accessibilityHidden(!showsCompactTitle)
                    Text("Speakers")
                        .font(self.theme.typography.caption)
                        .foregroundStyle(self.theme.palette.tertiaryText)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button("Edit speakers", systemImage: "pencil") {
                    self.presentAssignSpeakers(focusing: nil)
                }
                .fluidAction()
                .disabled(!self.isEditEnabled)
                self.copyTranscriptButton
            }
            FluidScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: self.theme.metrics.spacing.lg) {
                    ForEach(speakers) { speaker in
                        MeetingSpeakerChip(
                            title: self.displayName(for: speaker),
                            systemImage: speaker.isLocalUser
                                ? "person.crop.circle.badge.checkmark" : "person.crop.circle",
                            tint: self.chipTint(for: speaker) ?? self.theme.palette.primaryText,
                            action: { self.presentAssignSpeakers(focusing: speaker.id) }
                        )
                        .disabled(!self.isEditEnabled)
                        .contextMenu {
                            if let onSetLocalUserSpeaker = self.onSetLocalUserSpeaker {
                                Button(AppLocalization.text(speaker.isLocalUser ? "Remove You designation" : "Mark as You"),
                                       systemImage: speaker.isLocalUser ? "person.crop.circle.badge.minus" : "person.crop.circle.badge.checkmark") {
                                    onSetLocalUserSpeaker(speaker.isLocalUser ? nil : speaker.id)
                                }
                                .disabled(!self.isEditEnabled)
                                .help(AppLocalization.text("The You label applies only to this meeting."))
                            }
                        }
                    }
                }
                .padding(.vertical, self.theme.metrics.spacing.xs)
            }
        }
    }

    private var copyTranscriptButton: some View {
        FluidCopyButton(help: "Copy transcript", title: "Copy") {
            self.onCopyTranscript(self.session, self.showsProbableEchoes)
        }
    }

    private func moreMenu(hasText: Bool, protectsDraft: Bool) -> some View {
        Menu {
            if RecordingSharePresentation.ready(self.session) {
                Button(AppLocalization.text("Save to Pichi"), systemImage: "icloud.and.arrow.up") {
                    self.playback.stop()
                    self.pichiShare = .init(
                        session: self.session,
                        account: AppServices.shared.accountSession,
                        store: MeetingSessionStore.shared
                    )
                }
                .disabled(protectsDraft || !self.isAvailable)
                .accessibilityIdentifier("recordingShare.open")
            }
            Menu("Export", systemImage: "square.and.arrow.up") {
                Button("Text…") { self.onExportTranscript(self.session, .text, self.showsProbableEchoes) }
                Button("Markdown…") { self.onExportTranscript(self.session, .markdown, self.showsProbableEchoes) }
                Button("JSON…") { self.onExportTranscript(self.session, .json, self.showsProbableEchoes) }
            }
            .disabled(!hasText || self.documentSection != .transcript)
            Divider()
            self.renameMeetingAction
            if let autoGenerateTitle = self.autoGenerateTitleAction {
                autoGenerateTitle.button
            }
            Button("Redo transcript…", systemImage: "arrow.clockwise") { self.chooseRedo() }
                .disabled(!self.canRedoTranscript)
            Button("Undo correction", systemImage: "arrow.uturn.backward") { Task { _ = await self.undoCorrection() } }
                .disabled(!self.canUndo || !self.isEditEnabled || self.editedParagraphID != nil)
            if self.hasEchoSegments {
                Divider()
                Toggle("Show probable echo", isOn: self.$showsProbableEchoes)
                    .disabled(protectsDraft)
            }
            if let onOpenIntegrations {
                Divider()
                Button("Integrations…", systemImage: "link", action: onOpenIntegrations)
            }
            if let onClose {
                Divider()
                Button("Close transcript", systemImage: "xmark", action: onClose)
                    .keyboardShortcut(.cancelAction)
            }
        } label: {
            MeetingDocumentActionLabel(title: AppLocalization.text("More"), disclosure: true)
        }
        .fluidActionMenu()
        .meetingHoverFeedback()
        .sheet(item: self.$pichiShare) { RecordingShareSheet(presentation: $0) }
        .onChange(of: self.session.id) { _, _ in self.pichiShare = nil }
        .onChange(of: self.session.profileOwnership) { _, _ in self.pichiShare = nil }
        .onChange(of: self.session.retention.audioDeletedAt) { _, _ in self.pichiShare = nil }
        .help("More transcript actions")
        .accessibilityLabel("More transcript actions")
    }

    private var autoGenerateTitleAction: EditableTitleMenuAction? {
        self.onAutoGenerateTitle.map {
            .autoGenerateTitle(isGenerating: self.isGeneratingTitle, isEnabled: self.isQuiescent, action: $0)
        }
    }

    private var renameMeetingAction: some View {
        Button("Rename meeting…", systemImage: "pencil") {
            self.pendingRenameSessionText = self.session.displayTitle
            self.isRenamingSession = true
        }
        .disabled(!self.isRenameEnabled)
    }

    var isRenameEnabled: Bool { self.canRename ?? self.isQuiescent }
    /// Nothing else is working on this meeting right now.
    private var isAvailable: Bool { self.canEdit ?? self.isQuiescent }
    var isEditEnabled: Bool { self.isAvailable && !self.isWaiting && !self.isBeingSummarized && !self.session.needsTranscript }
    /// A correction would outdate the summary while it is written. Reading and listening go on.
    private var isBeingSummarized: Bool {
        let templates = self.appServices.meetingSummaryGeneration
        return self.appServices.activeMeetingSummarySession?.id == self.session.id
            || (templates.isRunning && templates.request?.sessionID == self.session.id)
    }

    private var canRegisterUndo: Bool {
        self.canUndo && self.isEditEnabled && self.documentSection == .transcript
            && self.editedParagraphID == nil
            && self.pendingUnknownSegmentIDs.isEmpty && !self.isRenamingSession
            && !self.isShowingAssignSpeakers && !self.isChoosingRetranscriptionLanguage
    }

    private func refreshUndoRegistration() {
        self.correctionUndo.refresh(
            manager: self.undoManager,
            sessionID: self.session.id,
            isEnabled: self.canRegisterUndo,
            action: self.undoCorrection
        )
    }

    /// The dictionary is no longer offered a word that was taken back.
    private func undoCorrection() async -> Bool {
        self.correctionStatus = nil
        return await self.onUndo()
    }

    private func displayName(for speaker: MeetingSessionSpeaker) -> String {
        MeetingTranscriptExporter.speakerDisplayName(speaker, language: AppLocalization.language)
    }

    private var meetingMetadata: some View {
        let duration = MeetingTranscriptExporter.durationText(self.session.duration)
        return VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
            HStack(spacing: self.theme.metrics.spacing.md) {
                Text(self.session.startedAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(AppLocalization.locale)))
                    .accessibilityIdentifier("meeting.metadata.start")
                    .fixedSize()
                    .help(self.session.startedAt.formatted(Date.FormatStyle(date: .complete, time: .shortened).locale(AppLocalization.locale)))
                Text("·").accessibilityHidden(true)
                Label(duration, systemImage: "clock")
                    .fixedSize()
                Text("·").accessibilityHidden(true)
                Label { Text(verbatim: self.sourceName) } icon: {
                    Image(systemName: self.session.mode.capturesComputerAudio ? "macwindow" : "person.2")
                }
                .lineLimit(1)
                    .help(self.sourceName + "\n" + AppLocalization.format("microphone: %@", self.session.selectedMicrophone.displayName))
                Text("·").accessibilityHidden(true)
                Label(self.transcriptLanguageName, systemImage: "globe")
                    .lineLimit(1)
                    .help("Transcript language")
            }
            .font(self.theme.typography.caption)
            .foregroundStyle(self.theme.palette.secondaryText)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(
                "\(self.session.startedAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(AppLocalization.locale))), " +
                    "\(duration), \(self.sourceName), " +
                    AppLocalization.format("microphone: %@", self.session.selectedMicrophone.displayName) + ", " +
                    AppLocalization.format("language: %@", self.transcriptLanguageName)
            )
            if let place = self.session.savedLocationLabel(language: AppLocalization.language) {
                Text(verbatim: place)
                    .accessibilityLabel(place)
                    .font(self.theme.typography.caption)
                    .foregroundStyle(self.theme.palette.secondaryText)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(place)
                    .accessibilityIdentifier("meeting.metadata.location")
            }
        }
    }

    private var transcriptLanguageName: String {
        AppLocalization.locale.localizedString(forIdentifier: self.session.languageCode) ?? MeetingRetranscriptionLanguage.displayName(for: self.session.languageCode)
    }

    private var sourceName: String {
        self.session.captureSourceName
    }

    private var emptyTranscriptDescription: String {
        if self.hasEchoSegments, !self.showsProbableEchoes {
            return AppLocalization.text("All transcript turns are marked as probable echo. Choose Show probable echo from the More menu to view them.")
        }
        if self.session.retention.audioDeletedAt != nil {
            return AppLocalization.text("No transcript text is available. The captured audio has been deleted.")
        }
        if self.session.hasRetryableAudio {
            return AppLocalization.text("No transcript text is available. The captured audio is saved on this Mac.")
        }
        if self.session.hasFinalizedAudio {
            return AppLocalization.text("No transcript text is available. Some captured audio is saved on this Mac.")
        }
        return AppLocalization.text("There is no transcript text or saved audio available for this meeting.")
    }

    private var statusText: String {
        switch self.session.state {
        case .completed: AppLocalization.text("Completed")
        case .failed: AppLocalization.text("Failed")
        case .interrupted: AppLocalization.text("Interrupted")
        case .processing: AppLocalization.text("Processing")
        case .recording, .recordingDegraded, .preparing, .stopping: AppLocalization.text("Recording")
        }
    }

    private var statusIcon: String {
        switch self.session.state {
        case .completed: "checkmark.circle.fill"
        case .failed: "xmark.circle.fill"
        case .interrupted: "exclamationmark.triangle"
        case .processing: "ellipsis.circle.fill"
        case .recording, .recordingDegraded, .preparing, .stopping: "record.circle.fill"
        }
    }

    private var statusColor: Color {
        switch self.session.state {
        case .completed: self.theme.palette.success
        case .failed: self.theme.look.destructive
        case .interrupted: self.theme.look.text
        case .processing: self.theme.palette.accent
        case .recording, .recordingDegraded, .preparing, .stopping: self.theme.look.destructive
        }
    }
}

struct MeetingFailureCanvas: View {
    let session: MeetingSession?
    let message: String
    let isRetrying: Bool
    /// Its transcription continues by itself, so nothing here failed or needs a retry.
    var isWaiting = false
    let onRetrySession: (MeetingSession) -> Void
    var onRestartSession: ((MeetingSession) -> Void)? = nil
    let onRevealAudio: (MeetingSession) -> Void
    let onRecordAgain: (MeetingSession) -> Void
    let onClose: (() -> Void)?
    let notes: MeetingNotesModel
    var onRename: ((String) -> Void)? = nil

    @Environment(\.theme) private var theme

    var savedTranscript: MeetingRecoveryTranscript? {
        self.session.flatMap(MeetingRecoveryTranscript.init(session:))
    }

    private var hasRecoverableAudio: Bool {
        self.session?.hasRetryableAudio == true
    }

    var canRetryProcessing: Bool {
        self.hasRecoverableAudio && !self.isWaiting
    }

    var canRestartProcessing: Bool {
        self.canRetryProcessing && self.session?.audioStorageMode == .retainedFiles && self.onRestartSession != nil
    }

    func restartProcessing() {
        guard self.canRestartProcessing, !self.isRetrying, let session else { return }
        self.onRestartSession?(session)
    }

    var title: String {
        if self.isWaiting { return AppLocalization.text("Waiting") }
        guard let session else { return AppLocalization.text("Meeting setup failed") }
        if session.stoppedRecordingByItself { return AppLocalization.text("Meeting recording was interrupted") }
        let lastFailureDomain = session.failures.last?.domain
        if lastFailureDomain == .processing ||
            (session.state == .interrupted && !session.processingAttempts.isEmpty)
        {
            return session.state == .interrupted
                ? AppLocalization.text("Meeting transcription was interrupted")
                : AppLocalization.text("Meeting transcription failed")
        }
        if self.hasRecoverableAudio {
            return session.state == .interrupted
                ? AppLocalization.text("Meeting recording was interrupted")
                : AppLocalization.text("Meeting recording failed")
        }
        return AppLocalization.text("Meeting setup failed")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xl) {
            HStack(spacing: self.theme.metrics.spacing.lg) {
                if self.isWaiting {
                    Label(self.title, systemImage: "clock")
                        .fluidText(.label)
                        .foregroundStyle(self.theme.look.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    FluidWarningLabel(self.title)
                }
                Spacer(minLength: 0)
                if let onClose {
                    FluidGlassControlGroup {
                        MeetingCloseTranscriptButton(action: onClose)
                    }
                }
            }
            MeetingDocumentTitle(title: self.session?.displayTitle ?? AppLocalization.text("Recording setup"))
                .editableTitle(
                    self.session?.displayTitle ?? "",
                    id: self.session?.editableTitleID ?? "",
                    enabled: self.onRename != nil,
                    editorFont: .fluidSystem(.largeTitle, design: .serif).weight(.medium),
                    singleClickEnabled: true,
                    onRename: { self.onRename?($0) }
                )
            FluidHairline()
            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xl) {
                Text(AppLocalization.text(self.message))
                    .font(self.theme.typography.body)
                    .foregroundStyle(self.theme.palette.primaryText)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if self.hasRecoverableAudio {
                    Label {
                        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
                            Text("Your captured audio is preserved")
                                .font(self.theme.typography.bodyStrong)
                            if self.canRetryProcessing {
                                Text("Retry transcription, or open the audio files on this Mac.")
                                    .font(self.theme.typography.caption)
                                    .foregroundStyle(self.theme.palette.secondaryText)
                            }
                        }
                    } icon: {
                        Image(systemName: "checkmark.shield")
                            .foregroundStyle(self.theme.palette.success)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    if self.canRestartProcessing {
                        Text(AppLocalization.text("Retry continues from the last saved step. Starting again discards processing progress and keeps your audio."))
                            .font(self.theme.typography.caption)
                            .foregroundStyle(self.theme.palette.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            FluidGlassControlGroup {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: self.theme.metrics.spacing.sm) { self.recoveryActions }
                    VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) { self.recoveryActions }
                }
            }
            // Pichi: a concealed meeting keeps its notes off screen, like its saved transcript.
            if let session, !session.isLocalContentConcealed {
                MeetingNotesSection(notes: self.notes)
                    .accessibilityIdentifier("meeting-failure-notes")
            }
            if let savedTranscript {
                savedTranscript
            } else if self.session?.needsTranscript == true {
                MeetingTranscriptReadingNotice()
            }
        }
    }

    @ViewBuilder
    private var recoveryActions: some View {
        if let session, self.hasRecoverableAudio {
            if self.canRetryProcessing {
                Button(action: { self.onRetrySession(session) }) {
                    if self.isRetrying {
                        HStack(spacing: self.theme.metrics.spacing.sm) {
                            ProgressView().controlSize(.small)
                            Text("Retrying…")
                        }
                    } else {
                        Label("Retry transcription", systemImage: "arrow.clockwise")
                    }
                }
                .fluidAction(.primary)
                .disabled(self.isRetrying)
            }
            if self.canRestartProcessing {
                Button(AppLocalization.text("Start processing again"), systemImage: "arrow.counterclockwise", action: self.restartProcessing)
                    .fluidAction()
                    .disabled(self.isRetrying)
                    .accessibilityIdentifier("meeting.restartProcessing")
            }
            Button("Show audio", systemImage: "folder", action: { self.onRevealAudio(session) })
                .fluidAction()
        }
        if let session {
            Button("Record again", systemImage: "arrow.counterclockwise.circle") {
                self.onRecordAgain(session)
            }
            .fluidAction(!self.hasRecoverableAudio ? .primary : .secondary)
            .disabled(self.isRetrying)
        }
    }
}

/// The saved words are readable even while the asynchronous speaker grouping is loading.
/// Use the current session on every render so a previous profile's rows cannot survive.
struct MeetingStoredTranscriptRows: View {
    struct Segment: Identifiable {
        let id: MeetingTranscriptSegmentID
        let start: MeetingMediaTime
        let text: String
    }

    let segments: [Segment]
    let hasMore: Bool
    @Environment(\.theme) private var theme

    init?(session: MeetingSession) {
        guard !session.isLocalContentConcealed else { return nil }
        let source = session.transcriptSegments
        let indices = source.indices.filter { !source[$0].isEcho && source[$0].hasReadableContent }
        guard !indices.isEmpty else { return nil }
        typealias Document = MeetingResultTranscriptProjection.Document
        let ordered = indices.sorted {
            (source[$0].start, source[$0].end, $0) < (source[$1].start, source[$1].end, $1)
        }
        var available = Document.maximumCharactersPerPage
        var preview: [Segment] = []
        var truncated = false
        for index in ordered.prefix(Document.maximumRowsPerPage) {
            guard available > 0 else { break }
            let member = source[index]
            let visible = member.text.prefix(available)
            preview.append(.init(id: member.id, start: member.start, text: String(visible)))
            available -= visible.count
            truncated = visible.endIndex < member.text.endIndex
        }
        self.segments = preview
        self.hasMore = truncated || preview.count < ordered.count
    }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: self.theme.metrics.spacing.lg) {
            ForEach(self.segments) { segment in
                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
                    Text(MeetingTranscriptExporter.timestampText(segment.start.seconds))
                        .font(self.theme.typography.codeCaption)
                    MeetingParagraphText(text: segment.text)
                }
            }
            if self.hasMore {
                ProgressView(AppLocalization.text("Preparing your transcript"))
            }
        }
    }
}

/// Recovery actions remain on the failure screen while the reader shows only
/// the same persisted, non-echo paragraphs available in transcript export.
struct MeetingRecoveryTranscript: View {
    let session: MeetingSession
    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale
    @State private var projection: MeetingResultTranscriptProjection?

    init?(session: MeetingSession) {
        guard !session.isLocalContentConcealed,
              session.transcriptSegments.contains(where: { !$0.isEcho && $0.hasReadableContent }) else { return nil }
        self.session = session
    }

    var body: some View {
        let source = MeetingTranscriptExporter.ReadingInput(self.session)
        let rows = self.projection?.rows(matching: source, includeEchoes: false) ?? []
        let language = PichiInterfaceLanguage(rawValue: self.locale.identifier) ?? AppLocalization.language
        LazyVStack(alignment: .leading, spacing: self.theme.metrics.spacing.lg) {
            Text("Saved transcript (may be incomplete)")
                .font(self.theme.typography.bodyStrong)
                .accessibilityAddTraits(.isHeader)
            if self.projection?.source != source, let saved = MeetingStoredTranscriptRows(session: self.session) {
                saved
            }
            ForEach(rows) { row in
                VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
                    HStack {
                        Text(MeetingTranscriptExporter.timestampText(row.paragraph.firstSegment.start.seconds))
                            .font(self.theme.typography.codeCaption)
                        if row.paragraph.showsSpeakerLabel,
                           let label = MeetingTranscriptExporter.captionLabel(for: row.presentation, language: language) {
                            Text(label).font(self.theme.typography.captionStrong)
                        }
                    }
                    .foregroundStyle(self.theme.palette.secondaryText)
                    MeetingParagraphText(text: row.paragraph.text)
                }
            }
        }
        .foregroundStyle(self.theme.palette.primaryText)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meeting-recovery-transcript")
        .loadMeetingTranscript(self.session, source: source, into: self.$projection)
    }
}

private struct MeetingAudioTranscriptNotice: View {
    let text: String
    var detail: String? = nil
    var isSubtle = false
    var visibleDetail: String? = nil
    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
            Label(AppLocalization.text(self.text), systemImage: self.isSubtle ? "info.circle" : "exclamationmark.triangle")
                .foregroundStyle(self.isSubtle ? self.theme.look.secondaryText : self.theme.look.text)
            if let visibleDetail {
                Text(visibleDetail).foregroundStyle(self.theme.look.secondaryText)
            }
        }
        .font(self.theme.typography.caption)
        .fixedSize(horizontal: false, vertical: true)
        .help(AppLocalization.text(self.detail ?? self.text))
    }
}

private struct MeetingTrackHealthRow: View {
    let title: String
    let systemImage: String
    let kind: MeetingAudioTrackKind
    let health: MeetingTrackHealth
    let isPaused: Bool
    var microphoneMuteState: MeetingMicrophoneMuteState = .notApplicable
    var isWaitingForCallMicrophone = false
    var onToggleMicrophone: (() -> Void)? = nil

    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale

    private var language: PichiInterfaceLanguage {
        PichiInterfaceLanguage(rawValue: self.locale.identifier) ?? AppLocalization.language
    }

    private var mutePresentation: MeetingMicrophoneMutePresentation {
        .init(state: self.microphoneMuteState)
    }

    private var showsCallWarning: Bool {
        self.isWaitingForCallMicrophone && !self.isPaused && self.microphoneMuteState == .unmuted && self.health.status == .healthy
    }

    private var statusText: String {
        if self.isPaused { return AppLocalization.text("Meeting recording paused", language: self.language, bundle: .main) }
        if self.showsCallWarning {
            return AppLocalization.text("Recording your microphone. Call mute sync is unconfirmed.", language: self.language, bundle: .main)
        }
        return self.mutePresentation.blocksMicrophone
            ? self.mutePresentation.title(language: self.language)
            : self.health.localizedStatusText(language: self.language)
    }
    private var helpText: String {
        guard !self.isPaused, self.mutePresentation.isMonitored else { return "\(self.title): \(self.statusText)" }
        let detail = self.mutePresentation.detail(language: self.language)
        return self.mutePresentation.blocksMicrophone ? detail : detail + "\n" + self.statusText
    }

    private var statusColor: Color {
        if self.isPaused { return self.theme.palette.secondaryText }
        if self.mutePresentation.blocksMicrophone { return self.theme.look.destructive }
        if self.showsCallWarning { return self.theme.palette.readableText(self.theme.palette.warning) }
        return switch self.health.status {
        case .healthy: self.theme.palette.success
        case .degraded, .unavailable: self.theme.look.text
        case .waiting, .stopped: self.theme.palette.secondaryText
        }
    }

    private var statusIcon: String {
        if self.isPaused { return "pause.circle.fill" }
        if self.mutePresentation.blocksMicrophone { return "lock.circle.fill" }
        if self.showsCallWarning { return "exclamationmark.triangle.fill" }
        return switch self.health.status {
        case .healthy: "checkmark.circle.fill"
        case .degraded, .unavailable: "exclamationmark.triangle"
        case .waiting: "ellipsis.circle"
        case .stopped: "stop.circle"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
            HStack(spacing: self.theme.metrics.spacing.sm) {
                // A button inside a Label's icon is folded into the static
                // accessibility label. Keep manual pause independently operable.
                HStack(spacing: self.theme.metrics.spacing.xs) {
                    if !self.isPaused, self.mutePresentation.isMonitored {
                        MeetingMicrophoneMuteIndicator(state: self.microphoneMuteState, onToggle: self.onToggleMicrophone)
                    } else {
                        Image(systemName: self.systemImage)
                            .accessibilityHidden(true)
                    }
                    Text(self.title)
                }
                .font(self.theme.typography.captionStrong)
                .foregroundStyle(self.theme.palette.secondaryText)
                .fixedSize()
                MeetingTrackLevel(kind: self.kind, shownWithoutRecording: self.health.level) { level in
                    FluidProgressBar(fraction: self.isPaused || self.mutePresentation.blocksMicrophone ? 0 : Double(level), height: 4)
                        .frame(width: 44)
                        .accessibilityLabel("\(self.title) level")
                }
                Image(systemName: self.statusIcon)
                    .font(self.theme.typography.caption)
                    .foregroundStyle(self.statusColor)
                    .accessibilityLabel(self.statusText)
                    .accessibilityHidden(self.showsCallWarning)
            }
            if self.showsCallWarning {
                Text(self.statusText)
                    .font(self.theme.typography.caption)
                    .foregroundStyle(self.statusColor)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("meeting.microphone.awaiting-call")
            } else if !self.mutePresentation.blocksMicrophone, self.health.status == .degraded || self.health.status == .unavailable {
                Text(self.statusText)
                    .font(self.theme.typography.caption)
                    .foregroundStyle(self.theme.look.text)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .help(self.helpText)
    }
}

private struct MeetingSpeakerChip: View {
    let title: String
    let systemImage: String
    let tint: Color
    let action: () -> Void

    @Environment(\.theme) private var theme
    var body: some View {
        Button(action: self.action) {
            HStack(spacing: self.theme.metrics.spacing.xs) {
                Label(self.title, systemImage: self.systemImage)
                Image(systemName: "chevron.right")
                    .font(.fluidSystem(size: 9, weight: .semibold))
                    .foregroundStyle(self.theme.palette.secondaryText)
            }
            .font(self.theme.typography.captionStrong)
            .foregroundStyle(self.tint)
        }
        .buttonStyle(.borderless)
        .meetingHoverFeedback()
        .help("Edit speaker names")
        .accessibilityLabel("Edit speaker name: \(self.title)")
    }
}

private struct MeetingParagraphText: View {
    let text: String
    @Environment(\.theme) private var theme

    var body: some View {
        Text(verbatim: self.text)
            .font(self.theme.typography.body)
            .foregroundStyle(self.theme.palette.primaryText)
            .lineSpacing(5)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MeetingTranscriptSegmentRow: View {
    let paragraph: MeetingTranscriptExporter.DisplayParagraph
    let displayedText: String
    let speakerName: String
    let showsSpeakerLabel: Bool
    let isUnknownSpeaker: Bool
    let speakerTint: Color?
    let onRenameSpeakerTapped: (() -> Void)?
    let onNameUnknown: () -> Void
    let reassignTargets: [MeetingSessionSpeaker]
    let isQuiescent: Bool
    let onReassign: (SessionSpeakerID) -> Void
    let canPlayAudio: Bool
    let isAudioExpanded: Bool
    let playback: MeetingSegmentPlayback
    let onPlayAudio: () -> Void
    let sound: TranscriptSound?
    let light: MeetingSpokenLight
    let isEditingText: Bool
    let allowsEditing: Bool
    let textIdentity: String
    let teachesDictionary: Bool
    @Binding var correctionStatus: TranscriptCorrectionStatus?
    let onBeginEdit: () -> Bool
    let onEndEdit: () -> Void
    let onLoseDraft: (String) -> Void
    let onSaveText: (DictionaryInlineTextEdit, String) async -> String?

    @Environment(\.theme) private var theme
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverOn
    @State private var isPointed = false
    @State private var editRequest = 0
    @StateObject private var words = TranscriptTextReference()

    private var segment: MeetingTranscriptSegment { self.paragraph.firstSegment }
    /// Pichi: without a name the text starts beside its time.
    private var missingNameInset: CGFloat { self.showsSpeakerLabel ? 0 : -self.theme.metrics.spacing.xs }
    /// Pichi: the buttons appear on the paragraph under the pointer, as in the history list, so a long meeting
    /// does not repeat them on every row. Whoever moves through the window without a pointer sees them all.
    /// While the whole recording plays they do not walk along with the voice: its player has the same button.
    private var showsActions: Bool {
        self.isPointed || self.isAudioExpanded && !self.playback.isWholeRecording || self.isVoiceOverOn || NSApp.isFullKeyboardAccessEnabled
    }

    var body: some View {
        HStack(alignment: .top, spacing: self.theme.metrics.spacing.lg) {
            Text(MeetingTranscriptExporter.timestampText(self.segment.start.seconds))
                .font(self.theme.typography.codeCaption)
                .foregroundStyle(self.theme.palette.secondaryText)
                .frame(width: 58, alignment: .leading)
                .frame(height: 28)
            VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
                HStack(spacing: self.theme.metrics.spacing.sm) {
                    if self.showsSpeakerLabel { self.speakerLabel }
                    Spacer(minLength: self.theme.metrics.spacing.md)
                    TranscriptCorrectionOffer(identity: self.textIdentity, status: self.$correctionStatus, isAmongButtons: true)
                    if self.isUnknownSpeaker {
                        Menu {
                            ForEach(self.reassignTargets) { target in
                                Button(MeetingTranscriptExporter.speakerDisplayName(target, language: AppLocalization.language)) {
                                    self.playback.stop()
                                    self.onReassign(target.id)
                                }
                            }
                            Divider()
                            Button("New speaker…", action: self.onNameUnknown)
                        } label: {
                            Label("Assign speaker", systemImage: "tag")
                        }
                        .fluidAction()
                        .opacity(self.showsActions ? 1 : 0)
                        .disabled(!self.isQuiescent || self.isEditingText)
                        .help("Tag this unknown paragraph with a speaker")
                        .accessibilityLabel("Assign speaker to unknown paragraph")
                    }
                    Button {
                        if self.isAudioExpanded { self.playback.stop() } else { self.onPlayAudio() }
                    } label: {
                        Label(self.isAudioExpanded ? AppLocalization.text("Close") : AppLocalization.text("Audio"), systemImage: self.isAudioExpanded ? "xmark" : "play.fill")
                            .frame(minWidth: 54)
                    }
                    .fluidAction()
                    .opacity(self.showsActions ? 1 : 0)
                    .disabled(!self.canPlayAudio && !self.isAudioExpanded)
                    .help(self.isAudioExpanded ? AppLocalization.text("Close audio player") : (self.canPlayAudio ? AppLocalization.text("Play this speaker chunk") : AppLocalization.text("Audio unavailable")))
                    .accessibilityLabel(self.isAudioExpanded ? AppLocalization.text("Close audio player") : AppLocalization.format("Play audio chunk for %@", self.speakerName))
                }
                // Pichi: hidden buttons take no room, however high they are. The name keeps its line of 28 points, and a
                // paragraph without a name has no line: its buttons appear in the gap above it.
                .frame(height: self.showsSpeakerLabel ? 28 : 0, alignment: self.showsSpeakerLabel ? .center : .bottom)
                // Pichi: words are corrected where they stand, with the editor of the dictation history.
                CorrectableTranscriptText(
                    text: self.displayedText, identity: self.textIdentity,
                    isEnabled: self.allowsEditing, savingEnabled: self.isQuiescent,
                    usesOwnerMenu: true, editRequest: self.editRequest, teachesDictionary: self.teachesDictionary,
                    sound: self.sound, status: self.$correctionStatus, showsOffer: false,
                    onBegin: self.onBeginEdit, onEnd: self.onEndEdit, onLoseDraft: self.onLoseDraft, save: self.onSaveText
                )
                .environment(\.transcriptTextReference, self.words)
                .background { self.light.behind(self.words) }
                .padding(.top, self.missingNameInset)
                if self.segment.isEcho {
                    Text("Probable echo").font(self.theme.typography.caption).foregroundStyle(self.theme.palette.secondaryText)
                }
            }
        }
        .pichiPointedParagraph(self.$isPointed, gap: self.theme.metrics.spacing.xxl)
        .contextMenu {
            Button("Edit text", systemImage: "pencil") { self.editRequest += 1 }
                .disabled(!self.isQuiescent || !self.allowsEditing || self.isEditingText)
            Button(AppLocalization.text("Audio"), systemImage: "play.fill", action: self.onPlayAudio)
                .disabled(!self.canPlayAudio || self.isAudioExpanded)
            if let onRenameSpeakerTapped = self.onRenameSpeakerTapped {
                Button("Rename Speaker", systemImage: "person.crop.circle", action: onRenameSpeakerTapped)
                    .disabled(!self.isQuiescent)
            }
            Menu(AppLocalization.text("Reassign to")) {
                ForEach(self.reassignTargets) { target in
                    Button(MeetingTranscriptExporter.speakerDisplayName(target, language: AppLocalization.language)) {
                        self.playback.stop()
                        self.onReassign(target.id)
                    }
                    .disabled(!self.isQuiescent)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            "\(MeetingTranscriptExporter.timestampText(self.segment.start.seconds)), \(self.speakerName), \(self.displayedText)"
        )
    }

    private var speakerLabel: some View {
        let name = Text(self.speakerName)
            .foregroundColor(self.nameColor)
            .fontWeight(.semibold)
            .font(self.theme.typography.bodySmallStrong)

        return HStack(spacing: 8) {
            if let onRenameSpeakerTapped = self.onRenameSpeakerTapped {
                Button(action: onRenameSpeakerTapped) {
                    HStack(spacing: 3) {
                        name
                        // Always shown, not hover-only, so the affordance survives an unfocused window.
                        Image(systemName: "chevron.right")
                            .font(.fluidSystem(size: 10, weight: .semibold))
                            .foregroundStyle(self.theme.palette.secondaryText)
                    }
                }
                .buttonStyle(.plain)
                .meetingHoverFeedback(cornerRadius: self.theme.metrics.corners.sm)
                .disabled(!self.isQuiescent)
                // No .help here: the tooltip lands on top of the turn's first line of text.
                .accessibilityLabel("Rename \(self.speakerName)")
                .pointerStyle(.link)
            } else {
                name
            }
        }
    }

    private var nameColor: Color {
        self.speakerTint ?? self.theme.palette.secondaryText
    }
}

/// Inline member editing: no recording/model work. Keep the draft on save
/// failure; the caller holds the starting segment revision for stale-edit protection.
struct MeetingTranscriptTextEditor: View {
    let canSave: Bool
    let onSave: (String) async -> String?
    let onCancel: () -> Void
    @Environment(\.theme) private var theme
    @State private var text: String
    @State private var isSaving = false
    @State private var errorMessage: String?
    @FocusState private var isFocused: Bool

    init(text: String, canSave: Bool = true, onSave: @escaping (String) async -> String?, onCancel: @escaping () -> Void) {
        self._text = State(initialValue: text)
        self.canSave = canSave
        self.onSave = onSave
        self.onCancel = onCancel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
            TextField("Transcript text", text: self.$text, axis: .vertical)
                .textFieldStyle(.plain)
                .font(self.theme.typography.body)
                .foregroundStyle(self.theme.palette.primaryText)
                .lineSpacing(5)
                .lineLimit(1...20)
                .background(DictationTextTarget())
                .focused(self.$isFocused)
                .fluidFieldChrome(isFocused: self.isFocused)
                .disabled(self.isSaving)
                .accessibilityLabel("Edit transcript paragraph")
                .onSubmit { self.save() }
                .onKeyPress(.return) {
                    self.save()
                    return .handled
                }
                .onExitCommand { if !self.isSaving { self.onCancel() } }
                .task {
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    self.isFocused = true
                }
            if let errorMessage {
                FluidWarningLabel(errorMessage)
            }
            HStack(spacing: self.theme.metrics.spacing.sm) {
                Text("Enter to save · Escape to cancel")
                    .font(self.theme.typography.caption)
                    .foregroundStyle(self.theme.palette.secondaryText)
                Spacer(minLength: 0)
                FluidGlassControlGroup {
                    HStack(spacing: self.theme.metrics.spacing.sm) {
                        Button("Cancel", action: self.onCancel)
                            .fluidAction()
                            .disabled(self.isSaving)
                        Button(self.isSaving ? AppLocalization.text("Saving…") : AppLocalization.text("Save"), action: self.save)
                            .fluidAction(.primary)
                            .keyboardShortcut(.return, modifiers: .command)
                            .disabled(!self.canSave || self.isSaving || self.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .appTheme(self.theme)
    }

    private func save() {
        guard self.canSave, !self.isSaving, !self.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        self.isSaving = true
        Task { @MainActor in
            self.errorMessage = await self.onSave(self.text)
            self.isSaving = false
            if self.errorMessage != nil { self.isFocused = true }
        }
    }
}

struct MeetingRetranscriptionLanguageSheet: View {
    let languages: [VoiceEngineLanguage]
    let currentLanguageCode: String
    @Binding var selection: String
    let isBusy: Bool
    let onCancel: () -> Void
    let onConfirm: () -> Void

    @Environment(\.theme) private var theme

    var body: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.lg) {
            Text("Redo transcript")
                .fluidText(.detailTitle)
            Text("Transcribe saved audio again with your latest saved replacements. Keep the current language or choose another. This replaces the transcript.")
                .fluidText(.body)
                .foregroundStyle(self.theme.look.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            Text("Your edits and speaker names are not kept.")
                .fluidText(.rowTitle)
                .foregroundStyle(self.theme.look.text)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("meeting.redo.losses")
            Menu {
                Picker("Language", selection: self.$selection) {
                    ForEach(self.languages) { language in
                        Text(language.localizedDisplayName(locale: AppLocalization.locale)).tag(language.id)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                Text(AppLocalization.locale.localizedString(forIdentifier: self.selection) ?? MeetingRetranscriptionLanguage.displayName(for: self.selection))
            }
            .fluidDropdownStyle(fillsWidth: true)
            .accessibilityLabel("Transcript language")
            .disabled(self.isBusy || self.languages.isEmpty)
            HStack {
                Button("Cancel", action: self.onCancel)
                    .fluidAction()
                    .keyboardShortcut(.cancelAction)
                    .disabled(self.isBusy)
                Spacer()
                Button(AppLocalization.text(self.isBusy ? "Transcribing…" : "Transcribe"), action: self.onConfirm)
                    .fluidAction(.primary)
                    .keyboardShortcut(.defaultAction)
                    .disabled(
                        self.isBusy || !MeetingRetranscriptionLanguage.canRetranscribe(
                            selection: self.selection,
                            currentLanguageCode: self.currentLanguageCode,
                            allowsSameLanguage: true
                        )
                    )
            }
        }
        .padding(self.theme.metrics.spacing.xl)
        .frame(width: 460)
        .fluidPopupDismissDisabled(self.isBusy)
    }
}
