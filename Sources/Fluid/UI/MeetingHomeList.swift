import AppKit
import SwiftUI

struct MeetingHomeActions {
    let openMeeting: (MeetingSessionID) -> Void
    let startRecording: () -> Void
    let retry: (MeetingSessionID) -> Void
    let revealAudio: (MeetingSession) -> Void
    let exportAudio: (MeetingSession) -> Void
    let exportTranscript: (MeetingSession, MeetingTranscriptExportFormat) -> Void
    let requestAudioDeletion: (MeetingSessionID) -> Void
    let requestDeletion: (MeetingSessionID) -> Void
    let rename: (MeetingSessionID, String) -> Void
    let recordAgain: (MeetingSession) -> Void
    let openIntegrations: () -> Void
    let openSettings: () -> Void
}

struct MeetingHomeList: View {
    let sessions: [MeetingSession]
    let historyErrorMessage: String?
    let actionErrorMessage: String?
    let isLoading: Bool
    let isQuiescent: Bool
    let canStartRecording: Bool
    let actions: MeetingHomeActions
    /// Pichi: per-meeting availability from the coordinator, so processing one meeting leaves the others editable.
    var canRenameSession: ((MeetingSessionID) -> Bool)? = nil
    var canMutateSession: ((MeetingSessionID) -> Bool)? = nil
    var canDeleteAudio: ((MeetingSession) -> Bool)? = nil
    /// A retry asked for while another meeting is being finished takes its turn after it.
    var canRetry: Bool? = nil
    /// What a meeting still being finished is doing; nil for every other meeting.
    var activityText: ((MeetingSessionID) -> String?)? = nil
    /// Grows with every recording that starts.
    var recordingsBegun = 0
    /// Pichi: hears what was searched for when a meeting opens, so that its transcript leads there.
    var onOpenFound: (String) -> Void = { _ in }

    @State private var renameSessionID: MeetingSessionID?
    @State private var renameDraft = ""
    @State private var searchText = ""
    @State private var transcriptSearch = MeetingListSearch.Found()
    @StateObject private var calendarConnection = MeetingCalendarConnection()

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled

    /// Row highlights extend past the text so it lines up with the header.
    private var rowOutset: CGFloat {
        self.theme.metrics.spacing.md
    }

    private var filteredSessions: [MeetingSession] {
        self.sessions.filter { MeetingListSearch.includes($0, query: self.searchText, found: self.transcriptSearch) }
    }

    /// Words said are still being looked up, so an empty list is not yet "no match".
    private var isSearchingTranscripts: Bool {
        let query = MeetingListSearch.normalized(self.searchText)
        return !query.isEmpty && query != self.transcriptSearch.query
    }

    /// Sessions arrive newest-first, so a first-seen-order bucket walk keeps groups chronological.
    private var groupedSessions: [(key: String, sessions: [MeetingSession])] {
        let calendar = Calendar.current
        var order: [String] = []
        var buckets: [String: [MeetingSession]] = [:]
        for session in self.filteredSessions {
            let key = Self.dayLabel(for: session.startedAt, calendar: calendar)
            if buckets[key] == nil {
                buckets[key] = []
                order.append(key)
            }
            buckets[key]?.append(session)
        }
        return order.map { (key: $0, sessions: buckets[$0] ?? []) }
    }

    private static func dayLabel(for date: Date, calendar: Calendar) -> String {
        if calendar.isDateInToday(date) { return AppLocalization.text("Today") }
        if calendar.isDateInYesterday(date) { return AppLocalization.text("Yesterday") }
        return date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted).locale(AppLocalization.locale))
    }

    var body: some View {
        VStack(spacing: 0) {
            self.header
            self.content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(self.theme.palette.contentBackground)
        // Behind a page the list is disabled, its alert with it, and an alert nobody can close blocks the window.
        // A row's menu that was open when the page came can still ask for one.
        .onChange(of: self.renameSessionID != nil && !self.isEnabled) { _, isBlocked in
            if isBlocked { self.renameSessionID = nil }
        }
        // An older search would hide the meeting just recorded.
        .onChange(of: self.recordingsBegun) { _, _ in self.searchText = "" }
        .alert("Rename Meeting", isPresented: Binding(
            get: { self.renameSessionID != nil && self.isEnabled },
            set: { if !$0 { self.renameSessionID = nil } }
        )) {
            // SwiftUI leaves the field of an alert empty from the second time on, unless the field is a new one.
            TextField("Meeting title", text: self.$renameDraft)
                .id(self.renameSessionID)
            Button("Cancel", role: .cancel) { self.renameSessionID = nil }
            Button("Rename") {
                if let id = self.renameSessionID, self.isRenameEnabled(id),
                   self.sessions.contains(where: { $0.id == id })
                {
                    self.actions.rename(id, self.renameDraft)
                }
                self.renameSessionID = nil
            }
            .disabled(!(self.renameSessionID.map(self.isRenameEnabled) ?? false)
                || self.renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    func isRenameEnabled(_ sessionID: MeetingSessionID) -> Bool {
        self.canRenameSession?(sessionID) ?? self.isQuiescent
    }

    func isMutationEnabled(_ sessionID: MeetingSessionID) -> Bool {
        self.canMutateSession?(sessionID) ?? self.isQuiescent
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.lg) {
            self.titleRow
            MeetingCalendarConnectBanner(connection: self.calendarConnection)
            self.searchField
                .meetingTranscriptSearch(self.searchText, in: self.sessions, found: self.$transcriptSearch)
            if let actionErrorMessage, !actionErrorMessage.isEmpty {
                Label(actionErrorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(self.theme.typography.bodySmall)
                    .foregroundStyle(self.theme.palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let historyErrorMessage, !self.sessions.isEmpty {
                Text(historyErrorMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, FluidPageLayout.inset)
        .padding(.top, FluidPageLayout.inset)
        .padding(.bottom, self.theme.metrics.spacing.md)
        .task { await self.calendarConnection.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await self.calendarConnection.refresh() }
        }
    }

    private var titleRow: some View {
        HStack(alignment: .firstTextBaseline, spacing: self.theme.metrics.spacing.sm) {
            MeetingDocumentTitle(title: AppLocalization.text("Meetings"))
            Text("\(self.sessions.count)")
                .font(self.theme.typography.badge)
                .foregroundStyle(self.theme.palette.secondaryText)
            Spacer()
            FluidGlassControlGroup {
                HStack(spacing: self.theme.metrics.spacing.sm) {
                    Button(action: self.actions.startRecording) {
                        Label("Start recording", systemImage: "record.circle")
                    }
                    .meetingGlassAction(prominent: true, spacious: true)
                    .disabled(!self.canStartRecording)
                    .keyboardShortcut("n", modifiers: .command)

                    Button(action: self.actions.openSettings) {
                        Label(AppBrand.text("FluidMeet settings"), systemImage: "gearshape")
                            .foregroundStyle(self.theme.palette.primaryText)
                    }
                    .labelStyle(.iconOnly)
                    .meetingGlassAction(circular: true)
                    .help(AppBrand.text("FluidMeet settings"))
                    .accessibilityHint("Change the saved recording application, microphone, and meeting defaults")
                }
            }
            .fixedSize()
        }
    }

    private var searchField: some View {
        HStack(spacing: self.theme.metrics.spacing.sm) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search meetings", text: self.$searchText).textFieldStyle(.plain)
                .background(DictationTextTarget())
            if !self.searchText.isEmpty {
                Button { self.searchText = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .meetingHoverFeedback()
                .accessibilityLabel("Clear meeting search")
            }
        }
        .padding(self.theme.metrics.spacing.md)
        .fluidDropdownSurface()
    }

    @ViewBuilder
    private var content: some View {
        if let historyErrorMessage, self.sessions.isEmpty {
            ContentUnavailableView(
                "History unavailable",
                systemImage: "exclamationmark.triangle",
                description: Text(historyErrorMessage)
            )
        } else if self.isLoading, self.sessions.isEmpty {
            ProgressView("Loading meetings…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if self.filteredSessions.isEmpty, self.isSearchingTranscripts {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if self.filteredSessions.isEmpty {
            ContentUnavailableView(
                self.searchText.isEmpty ? AppLocalization.text("No meetings yet") : AppLocalization.text("No matching meetings"),
                systemImage: self.searchText.isEmpty ? "person.2.wave.2" : "magnifyingglass",
                description: Text(
                    self.searchText.isEmpty
                        ? AppLocalization.text("Completed meetings will appear here.")
                        : AppLocalization.text("Try different words, or a title, app, or speaker.")
                )
            )
        } else {
            self.sessionList
        }
    }

    private var sessionList: some View {
        FluidScrollView {
            MeetingSessionStack(isShort: self.filteredSessions.count <= 40) {
                ForEach(self.groupedSessions, id: \.key) { group in
                    Section {
                        ForEach(group.sessions, content: self.row(for:))
                    } header: {
                        Text(group.key)
                            .font(self.theme.typography.caption)
                            .foregroundStyle(self.theme.palette.secondaryText)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, self.rowOutset)
                            .padding(.top, self.theme.metrics.spacing.lg)
                            .padding(.bottom, self.theme.metrics.spacing.xs)
                    }
                }
            }
            .padding(.horizontal, FluidPageLayout.inset - self.rowOutset)
            .padding(.bottom, FluidPageLayout.inset)
        }
    }

    private func row(for session: MeetingSession) -> some View {
        MeetingHomeRow(
            session: session,
            isQuiescent: self.isQuiescent,
            canRename: self.isRenameEnabled(session.id),
            isActionEnabled: session.offersTranscriptionRetry ? self.canRetry ?? self.isQuiescent : self.canStartRecording,
            activityText: self.activityText?(session.id),
            onSelect: {
                self.actions.openMeeting(session.id)
                self.onOpenFound(self.searchText)
            },
            onRetry: { self.actions.retry(session.id) },
            onRename: { self.actions.rename(session.id, $0) },
            onRecordAgain: { self.actions.recordAgain(session) },
            menu: { AnyView(self.contextMenu(for: session)) }
        )
        .contextMenu { self.contextMenu(for: session) }
        .overlay(alignment: .topTrailing) {
            Menu { self.contextMenu(for: session) } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .meetingHoverFeedback()
            .accessibilityLabel("Actions for \(session.displayTitle)")
            .padding(self.theme.metrics.spacing.sm)
        }
    }

    @ViewBuilder
    private func contextMenu(for session: MeetingSession) -> some View {
        Button("Rename…", systemImage: "pencil") {
            self.renameDraft = session.displayTitle
            self.renameSessionID = session.id
        }
        .disabled(!self.isRenameEnabled(session.id))
        Divider()
        if session.offersTranscriptionRetry {
            Button("Retry Transcription", systemImage: "arrow.clockwise") {
                self.actions.retry(session.id)
            }
            .disabled(!(self.canRetry ?? self.isQuiescent) || self.activityText?(session.id) != nil)
        }
        Button("Reveal Audio", systemImage: "folder") {
            self.actions.revealAudio(session)
        }
        .disabled(!session.hasFinalizedAudio)
        Button("Export Audio…", systemImage: "square.and.arrow.up") {
            self.actions.exportAudio(session)
        }
        .disabled(!session.hasFinalizedAudio)
        Button("Export Transcript (Text)…", systemImage: "doc.text") {
            self.actions.exportTranscript(session, .text)
        }
        .disabled(!session.transcriptSegments.contains(where: { !$0.isEcho }))
        Button("Export Transcript (Markdown)…", systemImage: "doc.richtext") {
            self.actions.exportTranscript(session, .markdown)
        }
        .disabled(!session.transcriptSegments.contains(where: { !$0.isEcho }))
        Button("Export Transcript (JSON)…", systemImage: "curlybraces") {
            self.actions.exportTranscript(session, .json)
        }
        .disabled(session.transcriptSegments.isEmpty)
        if session.hasFinalizedAudio, session.retention.audioDeletedAt == nil, session.state == .completed {
            Button("Delete Audio (Keep Transcript)…", systemImage: "waveform.slash") {
                self.actions.requestAudioDeletion(session.id)
            }
            .disabled(!(self.canDeleteAudio?(session) ?? self.isQuiescent))
        }
        Divider()
        Button("Integrations…", systemImage: "link", action: self.actions.openIntegrations)
        Divider()
        Button("Delete Meeting…", systemImage: "trash", role: .destructive) {
            self.actions.requestDeletion(session.id)
        }
        .disabled(!self.isMutationEnabled(session.id))
    }
}

private struct MeetingHomeRow: View {
    let session: MeetingSession
    let isQuiescent: Bool
    var canRename: Bool? = nil
    let isActionEnabled: Bool
    var activityText: String? = nil
    let onSelect: () -> Void
    let onRetry: () -> Void
    let onRename: (String) -> Void
    let onRecordAgain: () -> Void
    /// The title has a menu of its own, with Rename alone, which would open in place of the row's.
    let menu: () -> AnyView

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) {
            Button(action: self.onSelect) {
                HStack(alignment: .top, spacing: self.theme.metrics.spacing.md) {
                    self.tile
                    VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
                        Text(self.text.title)
                            .font(self.theme.typography.bodyStrong)
                            .foregroundStyle(self.theme.palette.primaryText)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .padding(.trailing, self.theme.metrics.spacing.xxl)
                        if let location = self.text.location {
                            Text(verbatim: location)
                                .font(self.theme.typography.caption)
                                .foregroundStyle(self.theme.palette.secondaryText)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                                .padding(.trailing, self.theme.metrics.spacing.xxl)
                                .help(location)
                                .accessibilityIdentifier("meeting.history.location.\(self.session.id)")
                        }
                        self.secondaryLine
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, self.theme.metrics.spacing.md)
                .padding(.vertical, self.theme.metrics.spacing.md)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // The button's label replaces its children's, so the notes icon is announced here.
            .accessibilityLabel(self.text.accessibilityLabel(status: self.statusText, source: self.sourceName))
            .contextMenu { self.menu() }
            .editableTitle(self.text.title, id: self.text.editableTitleID, enabled: self.canRename ?? self.isQuiescent, onRename: self.onRename)
            if let actionLabel {
                Button(actionLabel, action: self.performAction)
                    .buttonStyle(.borderless)
                    .meetingHoverFeedback()
                    .font(self.theme.typography.captionStrong)
                    .foregroundStyle(self.actionColor)
                    .disabled(!self.isActionEnabled)
                    .accessibilityLabel(self.actionAccessibilityLabel ?? actionLabel)
                    .accessibilityIdentifier("meeting.history.action.\(self.session.id)")
                    .padding(.leading, 18 + self.theme.metrics.spacing.md * 2)
                    .padding(.bottom, self.theme.metrics.spacing.sm)
            }
        }
        .background {
            RoundedRectangle(cornerRadius: self.theme.metrics.corners.md, style: .continuous)
                .fill(self.rowBackground)
                .animation(self.reduceMotion ? nil : .easeOut(duration: 0.14), value: self.isHovered && self.isEnabled)
        }
        .contentShape(Rectangle())
        .onHover { self.isHovered = $0 && self.isEnabled }
        .onChange(of: self.isEnabled) { _, enabled in
            if !enabled { self.isHovered = false }
        }
        .onDisappear { self.isHovered = false }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var tile: some View {
        if self.activityText != nil {
            ProgressView()
                .controlSize(.small)
                .frame(width: 18, height: 22)
        } else {
            Image(systemName: self.tileIcon)
                .font(self.theme.typography.bodySmall)
                .foregroundStyle(self.tileIconColor)
                .frame(width: 18, height: 22)
        }
    }

    private var secondaryLine: some View {
        HStack(spacing: self.theme.metrics.spacing.xs) {
            ForEach(Array(self.secondaryTextParts.enumerated()), id: \.offset) { index, part in
                if index > 0 {
                    Text("·").foregroundStyle(self.theme.palette.tertiaryText)
                }
                Text(part)
            }
            if self.session.notes != nil {
                Image(systemName: "note.text")
                    .padding(.leading, self.theme.metrics.spacing.xs)
                    .help("Has notes")
            }
        }
        .font(self.theme.typography.caption)
        .foregroundStyle(self.theme.palette.secondaryText)
        .lineLimit(1)
    }

    private func performAction() {
        if self.session.offersTranscriptionRetry { self.onRetry() } else { self.onRecordAgain() }
    }

    private var text: MeetingHomeRowText {
        MeetingHomeRowText(session: self.session)
    }

    private var timeText: String {
        self.session.startedAt.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(AppLocalization.locale))
    }

    private var secondaryTextParts: [String] {
        if let activityText { return [self.timeText, activityText] }
        switch self.session.state {
        case .completed:
            var parts = [self.timeText, Self.durationText(self.session.duration)]
            let speakers = self.session.readableSpeakers.count
            if speakers > 0 {
                parts.append(speakers == 1 ? AppLocalization.text("1 speaker") : AppLocalization.format("%lld speakers", speakers))
            }
            return parts
        case .interrupted:
            return [self.timeText, AppLocalization.text("Interrupted")]
        case .failed:
            return [self.timeText, AppLocalization.text("Failed")]
        case .processing:
            return [self.timeText, AppLocalization.text("Processing")]
        case .recording, .recordingDegraded, .preparing, .stopping:
            return [self.timeText, AppLocalization.text("Recording")]
        }
    }

    private var actionLabel: String? {
        guard self.activityText == nil else { return nil }
        if self.session.offersTranscriptionRetry { return AppLocalization.text("Retry") }
        return self.session.state == .failed ? AppLocalization.text("Record again") : nil
    }

    /// The row shows a short "Retry"; spoken output keeps the full sentence.
    private var actionAccessibilityLabel: String? {
        self.session.offersTranscriptionRetry ? AppLocalization.text("Retry transcription") : nil
    }

    private var actionColor: Color {
        self.session.state == .interrupted ? self.theme.palette.warning : self.theme.palette.accent
    }

    private var rowBackground: Color {
        if self.isHovered && self.isEnabled { return self.theme.palette.primaryText.opacity(0.06) }
        return .clear
    }

    private var sourceName: String {
        self.session.captureSourceName
    }

    private var statusText: String {
        if let activityText { return activityText }
        return switch self.session.state {
        case .completed: AppLocalization.text("Completed")
        case .failed: AppLocalization.text("Failed")
        case .interrupted: AppLocalization.text("Interrupted")
        case .processing: AppLocalization.text("Processing")
        case .recording, .recordingDegraded, .preparing, .stopping: AppLocalization.text("Recording")
        }
    }

    private var tileIcon: String {
        switch self.session.state {
        case .interrupted: "exclamationmark.triangle.fill"
        case .failed: "xmark.circle"
        default: "doc.text"
        }
    }

    private var tileIconColor: Color {
        switch self.session.state {
        case .interrupted: self.theme.palette.warning
        case .failed: Color(nsColor: .systemRed)
        default: self.theme.palette.secondaryText
        }
    }

    private static func durationText(_ duration: TimeInterval) -> String {
        MeetingHomeRowText.durationText(duration)
    }
}

/// Pichi's row details: the display title and saved place, with an editor id scoped to the owning
/// profile, so a profile switch cancels an inline rename even for the same meeting id.
struct MeetingHomeRowText: Equatable {
    let title: String
    let location: String?
    let editableTitleID: String
    /// Announces the row's notes icon, which the button's own label hides.
    let notesMarker: String?

    init(session: MeetingSession, language: PichiInterfaceLanguage = AppLocalization.language) {
        self.title = session.displayTitle(language: language)
        self.location = session.savedLocationLabel(language: language)
        self.editableTitleID = session.editableTitleID
        self.notesMarker = session.notes == nil ? nil : AppLocalization.text("Has notes", language: language, bundle: .main)
    }

    func accessibilityLabel(status: String, source: String) -> String {
        [self.title, status, source, self.location, self.notesMarker].compactMap { $0 }.joined(separator: ", ")
    }

    /// Whole minutes in the interface language, at least one, with hours from an hour on.
    /// The meeting list and the Dashboard show a meeting's length the same way.
    static func durationText(_ duration: TimeInterval, language: PichiInterfaceLanguage = AppLocalization.language) -> String {
        let totalMinutes = max(0, Int(duration / 60))
        if totalMinutes >= 60 {
            return AppLocalization.format("%lldh %lldm", language: language, bundle: .main, arguments: [totalMinutes / 60, totalMinutes % 60])
        }
        return AppLocalization.format("%lldm", language: language, bundle: .main, arguments: [max(1, totalMinutes)])
    }
}

/// A lazy stack rebuilds its rows whenever the cached page returns to the window.
private struct MeetingSessionStack<Content: View>: View {
    let isShort: Bool
    @ViewBuilder let content: Content

    var body: some View {
        if self.isShort {
            VStack(alignment: .leading, spacing: 2) { self.content }
        } else {
            LazyVStack(alignment: .leading, spacing: 2) { self.content }
        }
    }
}
