import AVFoundation
import Combine
import SwiftUI
import UIKit

/// Both the history swipe and the detail confirmation use the same admitted deletion.
enum MobileMeetingDeletionActions {
    @MainActor static func delete(_ session: MeetingSession, coordinator: MeetingSessionCoordinator,
                                 canDelete: @MainActor () -> Bool) async throws {
        guard !Task.isCancelled, !session.isLocalContentConcealed, canDelete() else { throw CancellationError() }
        try await coordinator.deleteSession(id: session.id, expectedOwnership: session.profileOwnership ?? .guest)
    }
}

/// What a confirmed action takes away for good: a recording, its audio, or the text with its edits.
enum MobileRecordingConfirmation {
    case meeting(MeetingSession), audio(MeetingSession), transcript(MeetingSession, restarts: Bool = false)

    /// The question before a meeting is transcribed again, from any of its pages. Without text nothing is replaced.
    static func beforeTranscribing(_ session: MeetingSession, restarts: Bool) -> Self? {
        session.needsTranscript || session.hasTranscriptText ? .transcript(session, restarts: restarts) : nil
    }

    var title: String {
        switch self {
        case .meeting: return "Delete Recording"
        case .audio: return "Delete Audio?"
        case .transcript: return "Redo transcript"
        }
    }
    var action: String {
        switch self {
        case .meeting: return "Delete"
        case .audio: return "Delete Audio"
        case .transcript: return "Transcribe"
        }
    }
    var message: String {
        switch self {
        case .meeting: return "Delete this recording with its transcript and audio?"
        case .audio: return "The transcript stays; the audio files are deleted."
        case .transcript: return "The saved audio is transcribed again. The new text replaces this transcript, including your edits and speaker names."
        }
    }
}

/// One short action of the window at a time. Recognition can run for minutes after Stop and belongs
/// to the coordinator, which refuses only work on the same meeting, so it never holds the window.
@MainActor
final class MobileMeetingOperations: ObservableObject {
    enum Kind { case window, recognition }
    @Published private(set) var isBusy = false

    // Multiple active iPad windows can see the same Stop. VoiceOver speaks
    // for the whole app, so only one window should announce each recording.
    private static var lastAnnouncedStop: MeetingSessionID?
    static func claimStopAnnouncement(for id: MeetingSessionID, in phase: ScenePhase) -> Bool {
        guard phase == .active, lastAnnouncedStop != id else { return false }
        lastAnnouncedStop = id
        return true
    }

    @discardableResult
    func start(_ kind: Kind = .window, _ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never>? {
        guard !isBusy else { return nil }
        guard kind == .window else { return Task { await operation() } }
        isBusy = true
        return Task { @MainActor in
            defer { isBusy = false }
            await operation()
        }
    }
}

/// Platform navigation and transient view state only. The shared coordinator owns every meeting.
struct MobileMeetingRoot: View {
    @ObservedObject var coordinator: MeetingSessionCoordinator
    @ObservedObject var asr: ASRService
    let store: any MeetingSessionStoring
    let privacy: PichiTranscriptPrivacyService
    @ObservedObject var required: MobileRequiredResources
    @ObservedObject var privacyActivation: MobilePrivacyActivation
    let microphones: @MainActor @Sendable () async throws -> MeetingMicrophoneCatalogSnapshot
    @ObservedObject private var settings = SettingsStore.shared
    @ObservedObject private var privateProfile = PrivateProfileService.shared
    @StateObject private var privatePresentation = MobilePrivatePresentationState()
    @StateObject private var accountInteraction: MobileAccountInteraction
    @StateObject private var cloudInteraction: MobileCloudInteraction
    let cloudPublication: PichiCloudPublicationService?
    /// The process idle timer by default; tests observe the recording screen's hold through their own.
    private let screenAwake: MobileScreenAwakeRegistry
    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    /// The private profile root keeps this tree disabled until the account and its storage are
    /// restored. History can only be read after that, so the first read follows this value.
    @Environment(\.isEnabled) private var isEnabled
    /// Another app's link is being answered: the list of recordings is neither shown nor read.
    @Environment(\.mobileLinkAnswering) private var answersLink
    /// When this window showed Account as its profile switched; the rebuilt window reopens it.
    /// A switch that fails leaves no rebuild, and the value expires instead of reopening later.
    @SceneStorage("mobile.accountRouteBeforeProfileSwitch") private var accountRouteRecordedAt: Double = 0
    private var destination: Destination {
        get { privatePresentation.destination }
        nonmutating set { privatePresentation.destination = newValue }
    }
    private var settingsPath: [MobileSettingsDestination] {
        get { privatePresentation.settingsPath }
        nonmutating set { privatePresentation.settingsPath = newValue }
    }
    @ScaledMetric(relativeTo: .body) private var preferredSidebarWidth: CGFloat = 220
    @State private var columnVisibility = NavigationSplitViewVisibility.all
    @StateObject private var historySnapshot: MeetingHistorySnapshot
    private var sessions: [MeetingSession] { historySnapshot.sessions }
    // The snapshot owns committed sessions; the Meetings stack keeps only pushed identities.
    private var historyPath: [MeetingSessionID] {
        get { privatePresentation.historyPath }
        nonmutating set { privatePresentation.historyPath = newValue }
    }
    private var copiedSessionID: MeetingSessionID? {
        get { privatePresentation.copiedSessionID }
        nonmutating set { privatePresentation.copiedSessionID = newValue }
    }
    private var search: String {
        get { privatePresentation.search }
        nonmutating set { privatePresentation.search = newValue }
    }
    @State private var transcriptSearch = MeetingListSearch.Found()
    @StateObject private var operations = MobileMeetingOperations()
    private var isDomainBusy: Bool { operations.isBusy }
    private var isBusy: Bool { isDomainBusy || privatePresentation.publications.busyCount > 0 }
    /// Transcribing one meeting never locks another; the processed one waits only for its own result.
    private func canChange(_ session: MeetingSession) -> Bool { !isBusy && coordinator.canMutateSession(session.id) }
    private func canCorrect(_ session: MeetingSession) -> Bool { !isBusy && coordinator.canCorrectTranscript(session.id) }
    /// The sheet stays open with its text while the meeting cannot take the edit.
    private func canSave(_ draft: MeetingEditDraft) -> Bool {
        if case .title = draft.kind { return !isBusy && (historySnapshot.isRenaming || coordinator.canRenameSession(draft.session.id)) }
        return canCorrect(draft.session)
    }
    private var error: String? {
        get { privatePresentation.error }
        nonmutating set { privatePresentation.error = newValue }
    }
    private var showError: Bool {
        get { privatePresentation.showError }
        nonmutating set { privatePresentation.showError = newValue }
    }
    private var showMicrophoneSettings: Bool {
        get { privatePresentation.showMicrophoneSettings }
        nonmutating set { privatePresentation.showMicrophoneSettings = newValue }
    }
    @State private var startFeedback = 0
    @State private var isStarting = false
    @State private var microphoneSnapshot = MeetingMicrophoneCatalogSnapshot(identities: [], defaultCoreAudioUID: nil)
    private var edit: MeetingEditDraft? {
        get { privatePresentation.edit }
        nonmutating set { privatePresentation.edit = newValue }
    }
    private var participantEdit: MeetingParticipantEditDraft? {
        get { privatePresentation.participantEdit }
        nonmutating set { privatePresentation.participantEdit = newValue }
    }
    private var speakerAssignment: MeetingSpeakerAssignmentDraft? {
        get { privatePresentation.speakerAssignment }
        nonmutating set { privatePresentation.speakerAssignment = newValue }
    }
    private var deletion: Deletion? {
        get { privatePresentation.deletion }
        nonmutating set { privatePresentation.deletion = newValue }
    }
    private var share: MeetingSharePayload? {
        get { privatePresentation.share }
        nonmutating set { privatePresentation.share = newValue }
    }
    @StateObject private var playback = MeetingSegmentPlayback()
    @State private var following = MobileTranscriptFollowing()
    @AppStorage(MobileTranscriptNotice.wordHintSeenKey) private var wordHintSeen = false
    // Projection is independent of microphone meters, pending audio, playback progress
    // and other frequent view invalidations. Keep one result for the visible transcript.
    private var transcriptWords: MobileTranscriptWords? {
        get { privatePresentation.transcriptWords }
        nonmutating set { privatePresentation.transcriptWords = newValue }
    }

    init(coordinator: MeetingSessionCoordinator, asr: ASRService, store: any MeetingSessionStoring,
         privacy: PichiTranscriptPrivacyService,
         required: MobileRequiredResources, privacyActivation: MobilePrivacyActivation,
         accountSession: AccountSessionService? = nil,
         cloudPublication: PichiCloudPublicationService? = nil,
         screenAwake: MobileScreenAwakeRegistry = .shared,
         microphones: @escaping @MainActor @Sendable () async throws -> MeetingMicrophoneCatalogSnapshot) {
        self.coordinator = coordinator; self.asr = asr; self.store = store
        self.screenAwake = screenAwake
        self.privacy = privacy; self.microphones = microphones
        self.required = required; self.privacyActivation = privacyActivation
        self.cloudPublication = cloudPublication
        self._cloudInteraction = StateObject(wrappedValue: MobileCloudInteraction(session: accountSession ?? AppServices.shared.accountSession))
        // Encrypted meetings stay in the Meetings list as locked rows.
        self._historySnapshot = StateObject(wrappedValue: MeetingHistorySnapshot(store: store, keepsConcealed: true, firstPageSize: 16))
        self._accountInteraction = StateObject(wrappedValue: MobileAccountInteraction(
            session: accountSession ?? AppServices.shared.accountSession,
            requireTransitionAdmission: { try PrivateProfileService.shared.requireTransitionAdmission() }))
    }

    /// Meetings lists every meeting and starts the next one; a recording itself is not a section.
    enum Destination: String, CaseIterable, Identifiable {
        case meetings, settings
        var id: String { rawValue }
        var title: String {
            switch self { case .meetings: return "Recordings"; case .settings: return "Settings" }
        }
        // Settings matches the desktop sidebar; Recordings uses the waveform of a voice recorder.
        var symbol: String {
            switch self { case .meetings: return "waveform"; case .settings: return "gearshape" }
        }
    }

    /// Detail actions use a confirmation; the history swipe commits directly.
    private typealias Deletion = MobileRecordingConfirmation

    /// The meeting whose audio is being captured. It owns the whole window until capture ends:
    /// no sections, Settings or other meetings, as in restricted mode, but with its live text.
    private var capturingSession: MeetingSession? {
        (Self.captureSessionID(coordinator.state) ?? stoppedText?.sessionID).flatMap { id in
            // With all its words a stopped recording is read on its own page.
            guard stoppedText?.page?.id != id else { return nil }
            return coordinator.currentSession?.id == id ? coordinator.currentSession : nil
        }
    }

    /// The live text of a recording that was just stopped. It stays until the finished page can show
    /// the same words, so the text never disappears between them.
    private var stoppedText: MobileStoppedText? {
        get { privatePresentation.stoppedText }
        nonmutating set { privatePresentation.stoppedText = newValue }
    }

    private static func captureSessionID(_ state: MeetingCoordinatorState) -> MeetingSessionID? {
        switch state {
        case .preparing(let id), .recording(let id), .recordingDegraded(let id), .stopping(let id): return id
        default: return nil
        }
    }

    var body: some View {
        // A stable container: its task, appearance and cleanup modifiers belong to the window,
        // not to whichever of the recording or the sections is currently shown inside it.
        ZStack {
            if let session = capturingSession {
                recording(session)
                    .mobileRecordingScreenAwake(coordinator: coordinator, showsTranscript: canPresent(session),
                                                registry: screenAwake)
            } else if UIDevice.current.userInterfaceIdiom == .pad && horizontalSizeClass == .regular {
                NavigationSplitView(columnVisibility: $columnVisibility) {
                    sidebar.navigationSplitViewColumnWidth(min: 200, ideal: min(340, max(220, preferredSidebarWidth)), max: 340)
                } detail: {
                    navigation(for: destination)
                }.navigationSplitViewStyle(.balanced)
            } else {
                TabView(selection: Binding(get: { destination }, set: selectSection)) {
                    ForEach(Destination.allCases) { item in
                        navigation(for: item)
                            .tag(item)
                            .tabItem { Label(AppLocalization.text(item.title), systemImage: item.symbol) }
                    }
                }
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if #available(iOS 26.0, *), showsTabRowStart {
                startBar.padding(.horizontal, 24)
            }
        }
        .foregroundStyle(theme.palette.primaryText)
        .background(theme.palette.windowBackground)
        .alert(AppLocalization.text("Error"), isPresented: $privatePresentation.showError) {
            if showMicrophoneSettings {
                Button(AppLocalization.text("Open Settings")) {
                    guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                    UIApplication.shared.open(url)
                }
            }
            Button(AppLocalization.text("OK"), role: .cancel) { error = nil }
        } message: { Text(error ?? "") }
        .sheet(item: $privatePresentation.edit) { draft in
            MeetingEditSheet(draft: draft, isBusy: !canSave(draft), cancel: { edit = nil }) { kind, updated in
                guard canSave(draft) else { return }
                edit = nil
                if case .title = kind { return rename(draft.session, to: updated) }
                run(session: draft.session) {
                    let result: MeetingSession
                    switch kind {
                    case .segment(let segment):
                        result = try await coordinator.editTranscriptText(sessionID: draft.session.id, segmentID: segment.id, text: updated,
                            expectedRevision: segment.revision, expectedText: segment.text, expectedOwnership: draft.session.profileOwnership ?? .guest)
                    case .title, .paragraph:
                        // A title has its own way to be saved, and the picker opens a revision-checked member editor.
                        throw MeetingDomainError.segmentNotFound
                    }
                    acceptCommittedSession(result)
                }
            }
        }
        .sheet(item: $privatePresentation.share) { payload in
            MobileActivitySheet(items: payload.items) { share = nil }
                .onDisappear { payload.cleanup() }
        }
        .sheet(item: $privatePresentation.speakerAssignment) { draft in
            MeetingSpeakerAssignmentSheet(draft: draft, cancel: { speakerAssignment = nil }) { segmentIDs, speakerID in
                guard canCorrect(draft.session) else { return }
                speakerAssignment = nil
                run(session: draft.session) {
                    let result: MeetingSession
                    if let segmentID = segmentIDs.first, segmentIDs.count == 1 {
                        result = try await coordinator.reassignSegment(sessionID: draft.session.id, segmentID: segmentID, to: speakerID, expectedOwnership: draft.session.profileOwnership ?? .guest)
                    } else {
                        result = try await coordinator.reassignSegments(sessionID: draft.session.id, segmentIDs: segmentIDs, to: speakerID, expectedOwnership: draft.session.profileOwnership ?? .guest)
                    }
                    acceptCommittedSession(result)
                }
            }
            .disabled(!canCorrect(draft.session))
        }
        .confirmationDialog(AppLocalization.text(deletion?.title ?? ""), isPresented: Binding(
            get: { deletion != nil }, set: { if !$0 { deletion = nil } }
        ), titleVisibility: .visible, presenting: deletion) { item in
            Button(AppLocalization.text(item.action), role: .destructive) {
                deletion = nil
                // The sound being prepared may be what goes now.
                privatePresentation.audioExport.cancel()
                if case let .transcript(session, restarts) = item { return transcribeAgain(session, restarts: restarts) }
                run {
                    playback.stop()
                    switch item {
                    case .transcript: break
                    case .meeting(let session):
                        try await deleteMeeting(session)
                    case .audio(let session):
                        guard canPresent(session) else { return }
                        try await coordinator.deleteAudio(sessionID: session.id, expectedOwnership: session.profileOwnership ?? .guest)
                    }
                }
            }
        } message: { item in Text(AppLocalization.text(item.message)) }
        .onAppear {
            // Only the scene's storage is captured, never this view and its own state object.
            let route = $accountRouteRecordedAt
            privatePresentation.recordAccountRoute = { showsAccount in
                route.wrappedValue = showsAccount ? Date().timeIntervalSince1970 : 0
            }
            if accountRouteRecordedAt > 0 {
                // A slow device can spend well over half a minute on the switch and its model changes.
                if Date().timeIntervalSince1970 - accountRouteRecordedAt < 120 { destination = .settings; settingsPath = [.account] }
                accountRouteRecordedAt = 0
            }
        }
        .task(id: isEnabled && !answersLink) {
            guard isEnabled, !answersLink else { return }
            await coordinator.ensureRestored()
            await refreshHistory(onEntry: true)
            await openRestoredRecovery()
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: capturingSession?.id)
        // iOS mutes haptics while the microphone records, so they mark the Start tap and the end of
        // capture rather than the recording states themselves. `.start` and `.stop` play on watchOS only.
        .sensoryFeedback(.impact(weight: .medium), trigger: startFeedback)
        .sensoryFeedback(trigger: coordinator.state) { previous, state in
            guard privateProfile.isPrivateDataVisible, PrivateProfileStorage.acceptsNewWork else { return nil }
            return Self.captureEndFeedback(from: previous, to: state)
        }
        // The app's UI-ready signal owns the launch sweep; its committed deletions reload History.
        .onChange(of: coordinator.retentionSweepRevision) { _, _ in Task { await refreshHistory() } }
        // A word was recognized by its sound after the text had been shown.
        .onReceive(MobileWordSounds.corrected) { acceptCommittedSession($0) }
        .onReceive(coordinator.audioDeletionSaved) { session in
            guard canPresent(session) else { return }
            privatePresentation.audioExport.cancel(ifExporting: session.id, owner: session.profileOwnership ?? .guest)
            historySnapshot.applyAudioDeletion(session)
        }
        .onChange(of: coordinator.liveTranscript.revision) { _, _ in
            guard case let .stopping(id) = coordinator.state else { return }
            stoppedText = MobileStoppedText.following(stoppedText, live: coordinator.liveTranscript, of: id)
        }
        .task(id: stoppedText?.reading) { await showStoppedText() }
        .task(id: stoppedText.map {
            MobileStoppedText.Stay(wait: .init($0.sessionID, in: coordinator.state), isOpen: $0.page != nil)
        }) { await leaveStoppedPage() }
        .onChange(of: coordinator.state) { previous, state in
            if case let .stopping(id) = state, previous != state {
                stoppedText = MobileStoppedText.following(nil, live: coordinator.liveTranscript, of: id)
                // Never scrolled, so it was read at its newest words.
                if stoppedText != nil, privatePresentation.readingPlace?.sessionID != id {
                    privatePresentation.readingPlace = .init(sessionID: id, start: nil)
                }
            } else if let id = stoppedText?.sessionID, MobileStoppedText.Wait(id, in: state) == .over { stoppedText = nil }
            if coordinator.isRecording { leavePage() }
            if case let .stopping(id) = state, previous != state, !answersLink, isEnabled,
               let session = capturingSession, session.id == id, canPresent(session),
               MobileMeetingOperations.claimStopAnnouncement(for: id, in: scenePhase) {
                AccessibilityNotification.Announcement(AppLocalization.text("Finishing recording…")).post()
            }
            // When capture ends, its meeting opens in Meetings: progress, transcript or recovery. A page that is open
            // since Stop is not opened again, unless the recording failed and needs an answer.
            if let id = Self.captureSessionID(previous), Self.captureSessionID(state) == nil, state != .idle,
               privateProfile.isPrivateDataVisible, stoppedText?.page?.id != id {
                destination = .meetings
                historyPath = [id]
            }
            // A start that fails over a pending recovery offer restores that offer right after its own
            // failure; the recoverable meeting replaces the empty attempt that just opened.
            if case .failed(let failedID?, _) = previous, historyPath == [failedID],
               let offer = coordinator.activeSession, offer.id != failedID,
               offer.state == .interrupted || offer.state == .failed {
                historyPath = [offer.id]
            }
            if Self.reloadsHistory(from: previous, to: state) {
                // A restored offer can reach onChange before or after the window's task.
                // Both must see the completed recovery scan before sharing its first read.
                switch (previous, state) {
                case (.idle, .interrupted), (.idle, .failed), (.idle, .completed):
                    let opening = isEnabled && !answersLink && !historySnapshot.hasLoaded
                    Task {
                        if opening { await coordinator.ensureRestored() }
                        await refreshHistory(onEntry: opening)
                    }
                default:
                    Task { await refreshHistory() }
                }
            }
        }
        .onChange(of: destination) { previous, selected in
            if previous == .settings, selected != .settings, settingsPath.last == .account {
                accountInteraction.cancelOwnedSignInOnDisappear()
            }
            leavePage()
        }
        .onChange(of: settingsPath) { previous, selected in
            if previous.last == .account, selected.last != .account {
                accountInteraction.cancelOwnedSignInOnDisappear()
            }
        }
        .modifier(MobileMicrophoneDiscovery(
            page: microphonePage,
            asr: asr,
            microphones: microphones,
            snapshot: $microphoneSnapshot,
            report: report
        ))
        .onChange(of: historyPath) { _, path in
            if !path.isEmpty { privatePresentation.offeredRecovery = true }
            leavePage()
        }
        .task(id: historyPath.last) {
            // A fast return must still find the queue that owns an edit made on the way out.
            guard let words = transcriptWords, words.session.id != historyPath.last else { return }
            await words.finishEditing()
            guard !Task.isCancelled, transcriptWords === words, words.session.id != historyPath.last else { return }
            transcriptWords = nil
        }
        // After Stop the coordinator already holds the complete recording.
        .onChange(of: historyPath.last.flatMap { $0 == coordinator.currentSession?.id ? nil : $0 }, initial: true) { _, id in
            historySnapshot.open(id)
        }
        .onDisappear {
            // Retire pending work without dismissing a valid same-profile payload.
            privatePresentation.retirePendingWork()
            privatePresentation.recordAccountRoute = nil
        }
        .onChange(of: settings.meetingAudioRetentionPolicy) { _, _ in
            Task { await coordinator.sweepExpiredAudio() }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: theme.metrics.spacing.xxl) {
            HStack {
                BrandMarkView(size: 34, color: theme.palette.accent)
                Text(AppBrand.appName).font(theme.typography.sectionTitle)
            }.padding(.vertical, 16)
            ForEach(Destination.allCases) { item in
                Button { selectSection(item) } label: {
                    Label(AppLocalization.text(item.title), systemImage: item.symbol)
                        .font(theme.typography.sidebarItem)
                        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                        .padding(.horizontal, 12)
                        .background(destination == item ? theme.palette.accent : .clear, in: RoundedRectangle(cornerRadius: theme.metrics.corners.md))
                        .foregroundStyle(destination == item ? theme.palette.accentForeground : theme.palette.primaryText)
                        // A clear background takes no touches; the full row does.
                        .contentShape(RoundedRectangle(cornerRadius: theme.metrics.corners.md))
                }.buttonStyle(.plain)
                    .accessibilityIdentifier("navigation.\(item.rawValue)")
                    .accessibilityAddTraits(destination == item ? .isSelected : [])
            }
            Spacer()
        }.padding(16).background(theme.palette.sidebarBackground)
    }

    private func selectSection(_ item: Destination) {
        if destination == item {
            switch item {
            case .settings: settingsPath.removeAll()
            case .meetings: historyPath.removeAll()
            }
        } else {
            destination = item
        }
    }

    @ViewBuilder private func navigation(for item: Destination) -> some View {
        // Each section owns its stack. A settings or meeting push must never cover another
        // section, and its explicit path survives switching sections or the adaptive layout.
        switch item {
        case .settings:
            NavigationStack(path: $privatePresentation.settingsPath) {
                sectionRoot(for: item)
            }
        case .meetings:
            NavigationStack(path: $privatePresentation.historyPath) { sectionRoot(for: item) }
        }
    }

    private func sectionRoot(for item: Destination) -> some View {
        Group {
            switch item {
            case .meetings:
                if privateProfile.isPrivateDataVisible { meetingList } else { concealedPrivateData }
            case .settings:
                MobileSettingsRoot(accountSession: accountInteraction.session, accountInteraction: accountInteraction,
                    cloudPublication: cloudPublication, cloudInteraction: cloudInteraction,
                    asr: asr, privacy: privacy, microphones: microphoneSnapshot.identities,
                    required: required, privacyActivation: privacyActivation,
                    publications: privatePresentation.publications,
                    canReplaySetup: coordinator.isQuiescent && !isBusy && asr.activeExclusiveActivity == nil
                        && asr.downloadingModelId == nil && privateProfile.isPrivateDataVisible
                        && !privateProfile.isTransitioning,
                    reportError: report) { if settingsPath.last != $0 { settingsPath.append($0) } }
            }
        }
        .navigationTitle(AppLocalization.text(item.title))
        .navigationBarTitleDisplayMode(.inline)
    }

    private var concealedPrivateData: some View {
        Text(AppLocalization.text("account.profile.unavailable"))
            .font(theme.typography.body).fixedSize(horizontal: false, vertical: true)
            .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .accessibilityIdentifier("meeting.profile.hidden")
    }

    private func concealedRecording(_ session: MeetingSession) -> some View {
        VStack(alignment: .leading, spacing: theme.metrics.spacing.lg) {
            MeetingLocalContentConcealmentView()
            if let cloudPublication {
                MobileCloudRecordingStatus(service: cloudPublication, interaction: cloudInteraction, recordingID: session.id)
            }
            Spacer()
        }.padding(24).frame(maxWidth: 840, maxHeight: .infinity, alignment: .topLeading)
            .frame(maxWidth: .infinity)
    }

    private func canPresent(_ session: MeetingSession) -> Bool {
        canAccessOwner(session) && !session.isLocalContentConcealed
    }

    private func canAccessOwner(_ session: MeetingSession) -> Bool {
        let profile = PrivateProfileStorage.current
        guard privateProfile.isPrivateDataVisible, PrivateProfileStorage.isReadable(profile) else { return false }
        return session.profileOwnership == MeetingProfileOwnership.guest
            || (session.profileOwnership?.matches(profile) ?? profile.isGuest)
    }

    private var compactHeight: Bool { verticalSizeClass == .compact }

    /// The recording screen and a finished transcript share one column, so text keeps its width and left
    /// edge after Stop.
    private var pageInset: CGFloat { horizontalSizeClass == .regular ? 24 : theme.metrics.spacing.lg }

    /// The whole window while capture runs: one status line, the live text, and Stop under the thumb.
    /// At most one explanation shows at a time, directly above Stop.
    private func recording(_ session: MeetingSession) -> some View {
        let finishing = coordinator.state == .stopping(session.id) || stoppedText?.sessionID == session.id
        let live = shownLiveText
        return VStack(alignment: .leading, spacing: compactHeight ? theme.metrics.spacing.sm : theme.metrics.spacing.md) {
            recordingStatus(session, finishing: finishing)
            if canPresent(session) {
                recordingSubject(session)
                MobileLiveTranscript(session: session, snapshot: live, pending: coordinator.pendingSpeech, hasAllWords: { written in
                    guard stoppedText?.sessionID == session.id, stoppedText?.written == nil else { return }
                    stoppedText?.written = written
                })
                    .id(session.id)
                    .environment(\.liveTranscriptPlace) { privatePresentation.readingPlace = .init(sessionID: session.id, start: $0) }
                    // This is the recording screen's only vertical scroll owner. Its viewport
                    // fills the remaining space; controls never compete for the same gesture.
                    .frame(maxHeight: .infinity)
                    .layoutPriority(1)
                    .accessibilityIdentifier("meeting.liveTranscript")
                    // Scrolled text is cut off a little below the title, not against it.
                    .padding(.top, compactHeight ? 0 : theme.metrics.spacing.xs)
                    .padding(.horizontal, pageInset)
                    .frame(maxWidth: MobileMeetingPage.readingWidth)
                    .frame(maxWidth: .infinity)
            } else if canAccessOwner(session), session.isLocalContentConcealed {
                MeetingLocalContentConcealmentView().padding(.horizontal, pageInset)
                Spacer()
            } else {
                concealedPrivateData
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(theme.palette.windowBackground)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meeting.recording")
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(alignment: .leading, spacing: theme.metrics.spacing.lg) {
                if finishing {
                    HStack(spacing: theme.metrics.spacing.sm) {
                        finishingIndicator
                        Text(AppLocalization.text("Finishing recording…"))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .font(theme.typography.bodyStrong)
                    .foregroundStyle(theme.palette.primaryText)
                    .frame(maxWidth: 560, minHeight: compactHeight ? 36 : 44)
                    .padding(.vertical, theme.metrics.spacing.md)
                    .frame(maxWidth: .infinity)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("meeting.stopping")
                } else {
                    recordingNotice(session)
                    Button { run(.recognition, requiresVisibleProfile: false) { _ = try await coordinator.stopAndTranscribe() } } label: {
                        Label(AppLocalization.text("Stop Recording"), systemImage: "stop.fill")
                            .font(theme.typography.bodyStrong)
                            .foregroundStyle(theme.palette.foreground(on: .red))
                            .frame(maxWidth: .infinity, minHeight: compactHeight ? 36 : 44)
                    }.buttonStyle(.borderedProminent).controlSize(.large).tint(.red)
                        .disabled(isDomainBusy || !coordinator.isRecording)
                        .accessibilityIdentifier("meeting.stop")
                        .frame(maxWidth: 560).frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, pageInset)
            .padding(.top, theme.metrics.spacing.lg)
            .padding(.bottom, compactHeight ? theme.metrics.spacing.sm : theme.metrics.spacing.md)
            .frame(maxWidth: MobileMeetingPage.readingWidth)
            .frame(maxWidth: .infinity)
            .background(theme.palette.toolbarBackground)
        }
    }

    /// The status line already says Recording, so a title or place shows only when it adds something.
    @ViewBuilder private func recordingSubject(_ session: MeetingSession) -> some View {
        let showsTitle = !compactHeight && session.hasDistinctMobileTitle
        let place = session.savedLocationLabel(language: AppLocalization.language)
        if showsTitle || place != nil {
            VStack(alignment: .leading, spacing: theme.metrics.spacing.xs) {
                if showsTitle {
                    Text(session.mobileTitle).font(theme.typography.bodyStrong).lineLimit(2)
                }
                if let place {
                    Text(verbatim: place)
                        .accessibilityLabel(place)
                        .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
                        .lineLimit(compactHeight ? 1 : 2)
                        .accessibilityIdentifier("meeting.recording.location")
                }
            }
            .padding(.horizontal, pageInset)
            .frame(maxWidth: MobileMeetingPage.readingWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    private var showsLiveText: Bool { shownLiveText.hasText }

    /// The coordinator lets the live text go a moment before the recording is ready.
    private var shownLiveText: MeetingLiveTranscriptSnapshot {
        coordinator.liveTranscript.hasText ? coordinator.liveTranscript : stoppedText?.live ?? coordinator.liveTranscript
    }

    /// Opens the recording's own page as soon as all its words are recognized. Who said the last of them is still being
    /// worked out and follows on that page.
    private func showStoppedText() async {
        guard let stopped = stoppedText, let first = stopped.written,
              [.capture, .processing].contains(MobileStoppedText.Wait(stopped.sessionID, in: coordinator.state)),
              let text = first.heard == stopped.live ? first.text : await first.words.written(stopped.live),
              !Task.isCancelled, let session = coordinator.currentSession, session.id == stopped.sessionID,
              session.transcriptIsComplete != false, canPresent(session) else { return }
        let page = MobileStoppedText.page(of: session, heard: stopped.live, written: text, lasted: coordinator.elapsedTime)
        guard page.hasTranscriptText else { return }
        if stopped.page == nil {
            await prepareWords(of: page)
            // The finished text may have come meanwhile, and it is never replaced by this one.
            guard !Task.isCancelled, stoppedText?.sessionID == page.id,
                  [.capture, .processing].contains(MobileStoppedText.Wait(page.id, in: coordinator.state)) else { return }
            destination = .meetings
            historyPath = [page.id]
        }
        stoppedText?.page = page
    }

    /// Lets the finished text take over once its words are there. Longer work shows its own progress page instead.
    private func leaveStoppedPage() async {
        guard let stopped = stoppedText else { return }
        // Another recording may be read meanwhile, and its words stay.
        let isRead = stopped.page == nil || historyPath.last == stopped.sessionID
        switch MobileStoppedText.Wait(stopped.sessionID, in: coordinator.state) {
        case .capture: return
        case .processing: try? await Task.sleep(for: stopped.longestWait)
        case .words:
            if isRead, let session = coordinator.currentSession, session.id == stopped.sessionID, canPresent(session) {
                await prepareWords(of: session)
            }
        case .over: break
        }
        guard !Task.isCancelled, stoppedText?.sessionID == stopped.sessionID else { return }
        stoppedText = nil
    }

    private func prepareWords(of session: MeetingSession) async {
        let job = privatePresentation.publications.start(affectsBusy: false, report: report) { admission in
            let projection = try await MeetingTranscriptExporter.readingParagraphs(for: session)
            guard privatePresentation.publications.canPublish(admission) else { return }
            if let words = transcriptWords, words.isText(of: session) {
                words.show(projection, of: session)
                return playback.show(places: MeetingSpokenWords.places(of: words.paragraphs), of: session.id)
            }
            let words = MobileTranscriptWords(projection, of: session, coordinator: coordinator,
                                              dictionary: .shared, accept: acceptCommittedSession)
            // The finished text takes the place of the one shown since Stop in the same picture.
            let replacesStopped = stoppedText?.page?.id == session.id && !session.processingAttempts.isEmpty
            if replacesStopped {
                await words.prepare()
                guard privatePresentation.publications.canPublish(admission) else { return }
                // Whoever reads the last words goes on seeing them, also when they get a paragraph of their own.
                if following.isAtEnd { privatePresentation.readingPlace = .init(sessionID: session.id, start: nil) }
            }
            transcriptWords = words
            if replacesStopped { return stoppedText = nil }
            // Only the first tap on a word needs the dictionaries, so the page opens without waiting for them.
            privatePresentation.publications.start(affectsBusy: false) { _ in await words.prepare() }
        }
        await withTaskCancellationHandler { await job?.value } onCancel: { job?.cancel() }
    }

    /// The finished page opens where its recording was being read: at the newest words, or higher up.
    private func openWhereRead(_ words: MobileTranscriptWords?, _ reader: ScrollViewProxy) {
        guard let words, let place = privatePresentation.readingPlace, place.sessionID == words.session.id else { return }
        guard let target = place.paragraph(in: words.paragraphs) else { return }
        let anchor: UnitPoint = place.start == nil ? .bottom : .top
        reader.scrollTo(target, anchor: anchor)
        Task {
            // The first jump only guesses the height of paragraphs that were never on the page.
            await Task.yield()
            reader.scrollTo(target, anchor: anchor)
            // An iPad makes the page twice while its columns appear, and only the second one stays.
            try? await Task.sleep(for: .milliseconds(500))
            if privatePresentation.readingPlace == place { privatePresentation.readingPlace = nil }
        }
    }

    @ViewBuilder private func recordingNotice(_ session: MeetingSession) -> some View {
        switch MobileRecordingNotice.current(
            isPaused: session.isCapturePaused && coordinator.isRecording,
            availability: coordinator.liveTranscript.availability,
            hasText: showsLiveText,
            quickerModel: MobileSpeechModelAdvice.quickerModel(settings: .shared, available: asr.availableMeetingModels)?.displayName,
            waitsForPhrases: MeetingLiveTextAudience.shared.waitsForPhrases(),
            speakerLabels: session.speakerLabelsEnabled == false ? nil : session.effectiveSpeakerProcessingMode,
            isCompactHeight: compactHeight, showsContent: canPresent(session)) {
        case .paused:
            Text(AppLocalization.text("Recording continues when the call or other audio ends. Stop keeps what was recorded."))
                .font(theme.typography.body).foregroundStyle(theme.palette.warning)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("meeting.recording.paused")
        case let .captions(reason):
            Text(MeetingUILocalization.captionAvailability(reason))
                .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("meeting.liveAvailability")
        case let .slowModel(quicker):
            Text(AppLocalization.format("Text appears late, because this voice engine is too slow for this device. After the recording you can switch to %@ in Settings.", quicker))
                .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("meeting.recording.slowModel")
        case .waitsForPhrases:
            Text(AppLocalization.text("Low Power Mode is on, so the text appears after each phrase."))
                .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("meeting.recording.waitsForPhrases")
        case let .speakerLabels(whileRecording):
            Text(AppLocalization.text(whileRecording ? "Speaker labels appear after enough speech has been collected."
                : "Speaker labels are added after recording."))
                .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        case nil:
            EmptyView()
        }
    }

    /// The elapsed time freezes at Stop. Never animate a live microphone while finishing.
    private func recordingStatus(_ session: MeetingSession, finishing: Bool) -> some View {
        Group {
            if finishing {
                Label(MeetingTranscriptExporter.timestampText(coordinator.elapsedTime), systemImage: "clock")
                    .monospacedDigit()
                    .foregroundStyle(theme.palette.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .accessibilityIdentifier("meeting.timer")
            } else {
                liveStatus(paused: session.isCapturePaused)
            }
        }
        .font(theme.typography.bodyStrong)
        .frame(minHeight: compactHeight ? 28 : 44)
        .padding(.horizontal, pageInset).padding(.vertical, theme.metrics.spacing.xs)
        .frame(maxWidth: MobileMeetingPage.readingWidth)
        .frame(maxWidth: .infinity)
        .background((finishing ? theme.palette.toolbarBackground : Color.red.opacity(colorScheme == .dark ? 0.22 : 0.08))
            .ignoresSafeArea(edges: [.top, .horizontal]))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("meeting.recordingStatus")
    }

    private func liveStatus(paused isPaused: Bool) -> some View {
        let red = theme.palette.readableText(.red)
        let state = HStack(spacing: theme.metrics.spacing.sm) {
            Image(systemName: isPaused ? "pause.circle.fill" : "record.circle.fill")
                .symbolEffect(.pulse, options: .repeating, isActive: coordinator.isRecording && !isPaused && !reduceMotion)
                .accessibilityHidden(true)
            Text(AppLocalization.text(isPaused ? "Recording paused" : "Recording"))
        }
        let level = AudioWaveformBars(color: red, barCount: 7, barWidth: 3, barSpacing: 3, minHeight: 3, maxHeight: 18,
            level: { CGFloat(coordinator.trackHealth[.microphone]?.level ?? 0) }, noiseThreshold: 0.02,
            isAnimating: coordinator.isRecording && !isPaused, isIdleWaveEnabled: false)
            .frame(width: 40, height: 20).accessibilityHidden(true)
        let timer = TimelineView(.periodic(from: .now, by: 1)) { _ in
            Text(MeetingTranscriptExporter.timestampText(coordinator.elapsedTime))
                .monospacedDigit()
                .accessibilityIdentifier("meeting.timer")
        }
        // Large text drops the level meter first, then puts the time on its own row.
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: theme.metrics.spacing.sm) {
                state
                level
                Spacer(minLength: theme.metrics.spacing.sm)
                timer
            }
            HStack(spacing: theme.metrics.spacing.sm) {
                state
                Spacer(minLength: theme.metrics.spacing.sm)
                timer
            }
            VStack(alignment: .leading, spacing: theme.metrics.spacing.xs) {
                state
                timer
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(red)
    }

    private func processing(_ session: MeetingSession, stage: MeetingProcessingStage) -> some View {
        let showsText = canPresent(session) && !session.transcriptSegments.isEmpty
        return VStack(alignment: .leading, spacing: showsText ? 0 : theme.metrics.spacing.lg) {
            VStack(alignment: .leading, spacing: theme.metrics.spacing.sm) {
                if !showsText || !compactHeight {
                    Label(AppLocalization.text("Preparing your transcript"), systemImage: "text.alignleft")
                        .font(theme.typography.sectionTitle)
                }
                if showsText {
                    processingStage(stage)
                } else if canPresent(session) {
                    HStack(alignment: .firstTextBaseline, spacing: theme.metrics.spacing.sm) {
                        Text(session.mobileTitle).font(theme.typography.title)
                            .accessibilityIdentifier("meeting.processing.title")
                        Button { edit = MeetingEditDraft(session: session, kind: .title, text: session.mobileTitle) } label: {
                            Image(systemName: "pencil").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                        }.disabled(isBusy || !coordinator.canRenameSession(session.id))
                            .accessibilityLabel(AppLocalization.text("Rename"))
                            .accessibilityIdentifier("meeting.processing.rename")
                    }
                    if let place = session.savedLocationLabel(language: AppLocalization.language) {
                        Text(verbatim: place)
                            .accessibilityLabel(place)
                            .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
                            .lineLimit(2)
                            .accessibilityIdentifier("meeting.processing.location")
                    }
                }
            }
            .padding(.horizontal, pageInset).padding(.top, compactHeight ? theme.metrics.spacing.sm : theme.metrics.spacing.lg)
            .frame(maxWidth: MobileMeetingPage.readingWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
            if showsText {
                // Text recognized so far, or the previous transcript, stays readable meanwhile.
                transcript(session)
            } else {
                processingStage(stage)
                    .padding(.horizontal, pageInset)
                    .frame(maxWidth: MobileMeetingPage.readingWidth, alignment: .leading)
                    .frame(maxWidth: .infinity)
                Spacer()
            }
        }
    }

    @ViewBuilder private var finishingIndicator: some View {
        if reduceMotion {
            Image(systemName: "hourglass").accessibilityHidden(true)
        } else {
            ProgressView().accessibilityHidden(true)
        }
    }

    private func processingStage(_ stage: MeetingProcessingStage) -> some View {
        HStack(spacing: theme.metrics.spacing.sm) {
            finishingIndicator
            Text(AppLocalization.text(stageTitle(stage)))
                .font(theme.typography.body).foregroundStyle(theme.palette.secondaryText)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("meeting.processing")
    }

    private func stageTitle(_ stage: MeetingProcessingStage) -> String {
        switch stage {
        case .pending, .saving: return "Saving"
        case .identifyingSpeakers: return "Identifying speakers"
        case .transcribing: return "Transcribing"
        case .finalizing, .completed: return "Finalizing"
        }
    }

    private func recovery(_ session: MeetingSession) -> some View {
        let isWaiting = coordinator.waitingProcessing.contains(session.id)
        return VStack(alignment: .leading, spacing: 16) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Without transcript text the title belongs here; otherwise the transcript shows it.
                    if session.transcriptSegments.isEmpty {
                        Text(session.mobileTitle).font(theme.typography.title)
                    }
                    Text(AppLocalization.text(MobileMeetingStatus.recoveryTitle(session, isWaiting: isWaiting)))
                        .font(theme.typography.sectionTitle)
                        .accessibilityIdentifier("meeting.recovery.title")
                    if isWaiting {
                        Text(AppLocalization.text("Your recording is waiting to be processed.")).foregroundStyle(theme.palette.secondaryText)
                    } else if session.stoppedRecordingByItself {
                        Text(AppLocalization.text("The recording ended before Stop was pressed. What was captured until then is kept."))
                            .foregroundStyle(theme.palette.warning)
                    } else if let failure = session.failures.last {
                        Text(AppLocalization.text(failure.message)).foregroundStyle(theme.palette.warning)
                    }
                    if session.transcriptSegments.isEmpty {
                        Text(AppLocalization.text(session.hasRetryableAudio ? "Your captured audio is preserved"
                            : "There is no transcript text or saved audio available for this recording."))
                            .font(theme.typography.bodySmall).foregroundStyle(theme.palette.secondaryText)
                    }
                    if session.hasRetryableAudio, !isWaiting {
                        Button(AppLocalization.text("Retry transcription")) { askToTranscribeAgain(session) }
                            .disabled(isBusy || !coordinator.isQuiescent).accessibilityIdentifier("meeting.retry")
                        if session.audioStorageMode == .retainedFiles {
                            Button(AppLocalization.text("Start processing again")) { askToTranscribeAgain(session, restarts: true) }
                                .disabled(isBusy || !coordinator.isQuiescent).accessibilityIdentifier("meeting.restartProcessing")
                            Text(AppLocalization.text("Retry continues from the last saved step. Starting again discards processing progress and keeps your audio."))
                                .font(theme.typography.bodySmall).foregroundStyle(theme.palette.secondaryText)
                        }
                    }
                }.padding(24)
            }.frame(maxHeight: session.transcriptSegments.isEmpty ? .infinity : 240)
            if !session.transcriptSegments.isEmpty { transcript(session) }
        }
    }

    private func askToTranscribeAgain(_ session: MeetingSession, restarts: Bool = false) {
        deletion = .beforeTranscribing(session, restarts: restarts)
        if deletion == nil { transcribeAgain(session, restarts: restarts) }
    }

    private func transcribeAgain(_ session: MeetingSession, restarts: Bool) {
        playback.stop()
        privatePresentation.audioExport.cancel()
        run(.recognition, session: session) {
            if restarts {
                _ = try await coordinator.restartProcessing(sessionID: session.id)
            } else {
                _ = try await coordinator.retryProcessing(sessionID: session.id)
            }
        }
    }

    /// Every meeting, newest first, with Start Recording always below it. A new user sees one place
    /// for meetings and one obvious action; search appears once there is something to search.
    private var meetingList: some View {
        let rows = sessions
        let query = search
        let matches = MeetingListSearch.matching(rows, query: query, found: transcriptSearch, showLocked: canAccessOwner)
        // Words said are still being looked up, so an empty list is not yet "no match".
        let searching = matches.isEmpty && transcriptSearch.isSearching(query, in: rows)
        return List(matches) { session in
            Button { historyPath = [session.id] } label: {
                VStack(alignment: .leading, spacing: theme.metrics.spacing.xs) {
                    if session.isLocalContentConcealed {
                        Label(AppLocalization.text("recording.protection.concealed.title"), systemImage: "lock.fill")
                            .font(theme.typography.bodyStrong)
                        Text(concealedSummary(session)).font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
                    } else {
                        Text(session.displayTitle).font(theme.typography.bodyStrong)
                            .accessibilityIdentifier("history.title.\(session.id)")
                        Text(historySummary(session)).font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
                            .accessibilityIdentifier("history.metadata.\(session.id)")
                        if let place = session.savedLocationLabel(language: AppLocalization.language) {
                            Text(verbatim: place)
                                .accessibilityLabel(place)
                                .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
                                .lineLimit(2)
                                .accessibilityIdentifier("history.location.\(session.id)")
                        }
                    }
                    if let cloudPublication {
                        MobileCloudRecordingStatus(service: cloudPublication, interaction: cloudInteraction, recordingID: session.id,
                                                   isInList: true)
                    }
                }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .alignmentGuide(.listRowSeparatorLeading) { dimensions in dimensions[.leading] }
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityIdentifier("history.session.\(session.id)")
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    // Deletion needs a presentable meeting, so an encrypted one offers no Delete here.
                    if !session.isLocalContentConcealed {
                        Button(AppLocalization.text("Delete"), role: .destructive) {
                            run(session: session) { try await deleteMeeting(session) }
                        }
                        .buttonStyle(.automatic)
                        .tint(.red)
                        .disabled(!canChange(session) || !canPresent(session))
                        .accessibilityIdentifier("history.delete.\(session.id)")
                    }
                }
        }
        .overlay {
            if matches.isEmpty, !historySnapshot.hasLoaded {
                VStack(spacing: theme.metrics.spacing.lg) {
                    ProgressView()
                        .controlSize(.large)
                        .tint(theme.palette.accent)
                    Text(AppLocalization.text("Loading recordings…"))
                        .font(theme.typography.bodySmall)
                        .foregroundStyle(theme.palette.secondaryText)
                }
                .padding(theme.metrics.spacing.xl)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("history.loading")
            } else if matches.isEmpty, !searching, historySnapshot.errorMessage == nil {
                if search.isEmpty {
                    // The first meeting's hint is the empty list itself.
                    ContentUnavailableView(AppLocalization.text("Make your first recording"), systemImage: "waveform",
                        description: Text(AppLocalization.text("Record anything and come back to its transcript.")))
                        .accessibilityIdentifier("meetings.empty")
                } else {
                    ContentUnavailableView(AppLocalization.text("No matching recordings"), systemImage: "magnifyingglass",
                        description: Text(AppLocalization.text("Try different words, or a title, app, or speaker.")))
                }
            }
        }
        // A query stays editable after its last meeting is deleted, so it never hides the next one.
        .modifier(MeetingSearch(isAvailable: !rows.isEmpty || !query.isEmpty, text: $privatePresentation.search))
        .meetingTranscriptSearch(query, in: rows, found: $transcriptSearch)
        .refreshable { await refreshHistory() }.accessibilityIdentifier("history.list")
        .mobileReadableColumn()
        .modifier(MobileMeetingStartPlacement(control: startBar))
        .navigationDestination(for: MeetingSessionID.self) { id in meetingPage(id) }
    }

    private var usesFloatingStart: Bool {
        MobileMeetingStartBar.usesFloatingLayout(idiom: UIDevice.current.userInterfaceIdiom,
            verticalSizeClass: verticalSizeClass, dynamicTypeSize: dynamicTypeSize)
    }

    private var showsTabRowStart: Bool {
        usesFloatingStart && MobileMeetingStartBar.showsTabRowAction(
            showingRecordings: destination == .meetings, historyIsAtRoot: historyPath.isEmpty,
            isCapturing: capturingSession != nil, privateDataVisible: privateProfile.isPrivateDataVisible)
    }

    /// Landscape phones share the native navigation row; configuration lives only in Settings.
    private var startBar: MobileMeetingStartBar {
        MobileMeetingStartBar(
            floating: usesFloatingStart,
            preparing: isStarting,
            startDisabled: isBusy || !coordinator.canStartNewRecording, start: beginMeeting)
    }

    /// A meeting's own page: its progress while processing, then its transcript or recovery.
    @ViewBuilder private func meetingPage(_ id: MeetingSessionID) -> some View {
        let stopped = stoppedText?.page.flatMap { $0.id == id ? historySnapshot.titled($0.titled(as: coordinator.currentSession)) : nil }
        // The coordinator's own meeting is newer than the list, which may not have read it yet.
        if let session = stopped ?? coordinator.currentSession.flatMap({ $0.id == id ? historySnapshot.titled($0) : nil })
            ?? sessions.first(where: { $0.id == id }) {
            Group {
                if stopped == nil, case .processing(id, let stage) = coordinator.state { processing(session, stage: stage) }
                else if canPresent(session) {
                    if session.needsTranscript {
                        if historySnapshot.unreadableID == id {
                            VStack(spacing: theme.metrics.spacing.lg) {
                                Text(AppLocalization.text("The completed transcript could not be loaded."))
                                Button(AppLocalization.text("Try again")) { historySnapshot.readOpenedAgain() }
                            }
                            .font(theme.typography.body).padding(pageInset)
                        } else {
                            ProgressView(AppLocalization.text("Preparing your transcript"))
                        }
                    } else if session.state == .failed || session.state == .interrupted {
                        recovery(session)
                    } else {
                        transcript(session)
                    }
                } else if canAccessOwner(session), session.isLocalContentConcealed { concealedRecording(session) }
                else { concealedPrivateData }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(theme.palette.toolbarBackground, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
        }
    }

    /// The title leaves the start out and this secondary line always shows it.
    private func historySummary(_ session: MeetingSession) -> String {
        var parts = [session.startedAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(AppLocalization.locale))]
        parts.append(MeetingTranscriptExporter.timestampText(session.duration))
        let speakerCount = session.readableSpeakers.count
        if speakerCount > 0 {
            parts.append(AppLocalization.format("%lld speakers", Int64(speakerCount)))
        }
        if case .processing(session.id, let stage) = coordinator.state {
            parts.append(AppLocalization.text(stageTitle(stage)))
        } else if let status = MobileMeetingStatus.listed(session, isWaiting: coordinator.waitingProcessing.contains(session.id)) {
            parts.append(AppLocalization.text(status))
        }
        return parts.joined(separator: " · ")
    }

    /// An encrypted meeting shows only when it started and how long it ran; its title stays hidden.
    private func concealedSummary(_ session: MeetingSession) -> String {
        [session.startedAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(AppLocalization.locale)),
         MeetingTranscriptExporter.timestampText(session.duration)].joined(separator: " · ")
    }

    /// The recording was just stopped and is not saved yet. Its page looks as it will, and what needs the saved
    /// recording waits.
    private func isStopped(_ session: MeetingSession) -> Bool { stoppedText?.page?.id == session.id }

    private func transcript(_ session: MeetingSession) -> some View {
        let export = MobileTranscriptExportRequest.of(session.id, in: $privatePresentation.exportRequest)
        let speakerIndices = MeetingSpeakerPalette.tintIndices(for: session.speakers)
        let names = Dictionary(uniqueKeysWithValues: session.readableSpeakers.map {
            ($0.id, MeetingTranscriptExporter.speakerDisplayName($0, language: AppLocalization.language))
        })
        // The text stays while a newer reading of the same recording is prepared.
        let words = transcriptWords.flatMap { $0.isText(of: session) ? $0 : nil }
        return ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: theme.metrics.spacing.lg) {
                    VStack(alignment: .leading, spacing: theme.metrics.spacing.sm) {
                        Text(session.displayTitle).font(theme.typography.title)
                            .accessibilityIdentifier("transcript.title")
                        transcriptMetadata(session)
                        if let reason = session.expiredKeepAliveNotice {
                            Text(reason)
                                .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("transcript.endReason")
                        }
                    }
                    if let cloudPublication, !isStopped(session) {
                        MobileCloudRecordingStatus(service: cloudPublication, interaction: cloudInteraction,
                            recordingID: session.id, showsActions: true)
                    }
                    if session.showsIncompleteTranscriptNotice {
                        VStack(alignment: .leading, spacing: theme.metrics.spacing.xs) {
                            Label(AppLocalization.text("Some recorded audio was not transcribed."),
                                  systemImage: "exclamationmark.triangle")
                                .foregroundStyle(theme.palette.warning)
                            if let detail = MeetingTranscriptExporter.coverageDescription(in: session, language: AppLocalization.language) {
                                Text(detail).foregroundStyle(theme.palette.secondaryText)
                            }
                        }
                        .font(theme.typography.caption)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("transcript.incomplete")
                    }
                    if !session.readableSpeakers.isEmpty {
                        // One row on every width, so each name is the same height and size.
                        ScrollView(.horizontal) {
                            HStack(spacing: theme.metrics.spacing.sm) {
                                ForEach(session.readableSpeakers) { speaker in
                                    participantButton(speaker, session: session, colorIndex: speakerIndices[speaker.id])
                                }
                            }
                        }.scrollIndicators(.hidden).accessibilityIdentifier("transcript.speakers")
                        // Keep the editor in the vertical transcript scroll hierarchy, rather
                        // than inside the horizontal participant strip.
                        if let draft = participantEdit, draft.sessionID == session.id, draft.paragraphID == nil,
                           let speaker = session.speakers.first(where: { $0.id == draft.speakerID }) {
                            participantEditor(speaker, session: session, draft: draft)
                        }
                    }
                    // Told until the first correction shows the gesture is known.
                    if !wordHintSeen, let words, session.hasTranscriptText, !words.isUnfinished || isStopped(session) {
                        Text(AppLocalization.text(session.readableSpeakers.isEmpty ? "transcript.word.hint.words" : "transcript.word.hint"))
                            .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
                    }
                    if let reason = session.missingTranscriptReason {
                        VStack(alignment: .leading, spacing: theme.metrics.spacing.sm) {
                            Text(AppLocalization.text("No transcript text")).font(theme.typography.bodyStrong)
                            Text(AppLocalization.text(reason)).font(theme.typography.body)
                                .foregroundStyle(theme.palette.secondaryText)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("transcript.empty")
                    }
                    if let words {
                        MeetingTranscriptParagraphs(words: words) { paragraph in
                            transcriptParagraph(paragraph, of: words, session: session, names: names)
                        }
                    }
                }
                .padding(.horizontal, pageInset).padding(.vertical, theme.metrics.spacing.lg)
                .frame(maxWidth: MobileMeetingPage.readingWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
            }.accessibilityIdentifier("meeting.transcript")
                .onAppear {
                    following.bring = { reader.scrollTo($0, anchor: .center) }
                    openWhereRead(words, reader)
                }
                .onChange(of: words.map(ObjectIdentifier.init)) { _, _ in openWhereRead(words, reader) }
                .scrollDismissesKeyboard(.interactively)
                .safeAreaInset(edge: .bottom, spacing: 0) { transcriptBottomBar(session, words: words, names: names) }
                .toolbar { transcriptToolbar(session, words: words) }
                .sheet(item: Binding(get: {
                    privatePresentation.pichiShare?.id == session.id ? privatePresentation.pichiShare : nil
                }, set: { privatePresentation.pichiShare = $0 })) { RecordingShareSheet(presentation: $0) }
                .onChange(of: session.retention.audioDeletedAt) { _, deleted in
                    guard deleted != nil else { return }
                    if privatePresentation.pichiShare?.id == session.id { privatePresentation.pichiShare = nil }
                    privatePresentation.audioExport.cancel(ifExporting: session.id, owner: session.profileOwnership ?? .guest)
                }
                .sheet(item: export, onDismiss: { performPendingExport(session) }) { request in
                    MobileTranscriptExportSheet(options: .init(session), choose: {
                        export.wrappedValue = .init(id: request.id, choice: $0)
                    }, close: { export.wrappedValue = nil })
                }
                .background {
                    // While something else is typed or open, the keyboard belongs to that.
                    if let words, participantEdit == nil, edit == nil, speakerAssignment == nil, share == nil {
                        Button(AppLocalization.text("Undo correction")) { words.undoLatest() }.keyboardShortcut("z").opacity(0).accessibilityHidden(true)
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
                    guard let draft = participantEdit, draft.sessionID == session.id else { return }
                    withAnimation { reader.scrollTo(draft.id, anchor: .bottom) }
                }
                .task(id: participantEdit?.id) {
                    guard let draft = participantEdit, draft.sessionID == session.id else { return }
                    // Wait for the expanded editor to enter the scroll layout. This task is
                    // cancelled with its view or a different tapped participant.
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    withAnimation { reader.scrollTo(draft.id, anchor: .bottom) }
                }
                .onChange(of: participantEdit?.id, initial: true) { _, draft in following.isHeld = draft != nil }
                .onChange(of: session.profileOwnership) { _, _ in
                    playback.stop(); edit = nil; participantEdit = nil; speakerAssignment = nil
                }
                .task(id: MeetingTranscriptExporter.ReadingInput(session)) { await prepareWords(of: session) }
        }
        // Keep the last readable line out from under a floating tab bar.
        .clipped()
    }

    private func participantButton(_ speaker: MeetingSessionSpeaker, session: MeetingSession, colorIndex: Int?) -> some View {
        let tint = MeetingSpeakerPalette.labelColor(forSpeakerIndex: colorIndex, theme: theme, colorScheme: colorScheme)
        return Button {
            participantEdit = MeetingParticipantEditDraft(sessionID: session.id, speaker: speaker)
        } label: {
            HStack(spacing: theme.metrics.spacing.sm) {
                Circle().fill(tint).frame(width: 8, height: 8).accessibilityHidden(true)
                Text(MeetingTranscriptExporter.speakerDisplayName(speaker, language: AppLocalization.language))
                    .font(theme.typography.captionStrong)
                    .foregroundStyle(theme.palette.primaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, theme.metrics.spacing.md)
            .frame(minHeight: 36)
            .background(theme.palette.cardBackground, in: Capsule())
            .overlay(Capsule().strokeBorder(theme.palette.cardBorder))
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("transcript.speaker.\(speaker.id)")
        .accessibilityHint(AppLocalization.text("Speaker name"))
        .disabled(!canCorrect(session))
    }

    /// Start, length and place on one line where they fit.
    private func transcriptMetadata(_ session: MeetingSession) -> some View {
        let start = Text(session.startedAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(AppLocalization.locale)))
        let duration = Text(MeetingTranscriptExporter.timestampText(session.duration))
        let place = session.savedLocationLabel(language: AppLocalization.language)
        let when = ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: theme.metrics.spacing.xs) {
                start.accessibilityIdentifier("transcript.metadata.start")
                Text(verbatim: "·").accessibilityHidden(true)
                duration.monospacedDigit().accessibilityIdentifier("transcript.metadata.duration")
            }
            VStack(alignment: .leading, spacing: theme.metrics.spacing.xs) {
                start.accessibilityIdentifier("transcript.metadata.start")
                duration.monospacedDigit().accessibilityIdentifier("transcript.metadata.duration")
            }
        }
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: theme.metrics.spacing.xs) {
                when
                if let place {
                    Text(verbatim: "·").accessibilityHidden(true)
                    Text(verbatim: place).accessibilityLabel(place).lineLimit(1)
                        .accessibilityIdentifier("transcript.location")
                }
            }
            VStack(alignment: .leading, spacing: theme.metrics.spacing.xs) {
                when
                if let place {
                    Text(verbatim: place).accessibilityLabel(place).lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("transcript.location")
                }
            }
        }
        .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
    }

    /// Copy, share and the rest, where the system keeps them.
    @ToolbarContentBuilder private func transcriptToolbar(_ session: MeetingSession, words: MobileTranscriptWords?) -> some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            // The desktop transcript's copy confirmation.
            let copied = copiedSessionID == session.id
            Button { copyTranscript(session) } label: {
                Label(AppLocalization.text(copied ? "Copied" : "Copy"), systemImage: copied ? "checkmark" : "doc.on.doc")
            }.buttonStyle(.automatic).disabled(!session.hasTranscriptText || isStopped(session)).accessibilityIdentifier("transcript.copy")
                .accessibilityLabel(AppLocalization.text(copied ? "Transcript copied" : "Copy transcript"))
            Button { privatePresentation.exportRequest = .init(id: session.id) } label: {
                Label(AppLocalization.text("Export"), systemImage: "square.and.arrow.up")
            }.buttonStyle(.automatic)
                .disabled(!MobileTranscriptExportOptions(session).offersAnything || isStopped(session) || privatePresentation.audioExport.sessionID != nil)
                .accessibilityIdentifier("transcript.share")
            Menu {
                if RecordingSharePresentation.ready(session) {
                    Button(AppLocalization.text("Save to Pichi"), systemImage: "icloud.and.arrow.up") {
                        playback.stop()
                        privatePresentation.pichiShare = .init(session: session, account: accountInteraction.session, store: store, privacy: privacy) {
                            _ = await Self.saved(session, with: words)
                        }
                    }
                    .disabled(!canPresent(session) || words?.isUnfinished == true)
                    .accessibilityIdentifier("recordingShare.open")
                }
                Button(AppLocalization.text("Rename")) { edit = MeetingEditDraft(session: session, kind: .title, text: session.mobileTitle) }
                if let words, words.hasDictionary {
                    Button(AppLocalization.text("transcript.word.all")) { words.correctAll() }
                        .disabled(!canCorrect(session))
                        .accessibilityIdentifier("transcript.correctAll")
                }
                if let words, coordinator.canUndoCorrection(sessionID: session.id) {
                    Button(AppLocalization.text("Undo correction")) { words.undoLatest() }
                        .disabled(!canCorrect(session))
                        .accessibilityIdentifier("transcript.undo")
                }
                if session.hasRetryableAudio {
                    Button(AppLocalization.text("Retry transcription")) { askToTranscribeAgain(session) }
                        .disabled(!coordinator.isQuiescent)
                }
                Divider()
                if session.hasFinalizedAudio && session.retention.audioDeletedAt == nil {
                    Button(AppLocalization.text("Delete Audio"), role: .destructive) { deletion = .audio(session) }
                        .disabled(!coordinator.canDeleteAudio(of: session))
                }
                Button(AppLocalization.text("Delete Recording"), role: .destructive) { deletion = .meeting(session) }
                    .disabled(!coordinator.canMutateSession(session.id))
            } label: { Label(AppLocalization.text("More"), systemImage: "ellipsis.circle") }
                .accessibilityIdentifier("transcript.more")
        }
    }

    /// What only the open page needs ends with it, also when another app starts the next recording.
    private func leavePage() {
        playback.stop(); participantEdit = nil
        privatePresentation.exportRequest = nil
        privatePresentation.audioExport.cancel()
    }

    private func performPendingExport(_ session: MeetingSession) {
        guard let export = MobileTranscriptExportRequest.takeChoice(for: session.id, in: $privatePresentation.exportRequest) else { return }
        switch export {
        case .text: exportTranscript(session, json: false)
        case .json: exportTranscript(session, json: true)
        case .protectedText: exportProtectedTranscript(session)
        case .audio: exportAudio(session)
        }
    }

    /// One player for the whole page, what was just copied, and what was just corrected.
    private func transcriptBottomBar(_ session: MeetingSession, words: MobileTranscriptWords?,
                                     names: [SessionSpeakerID: String]) -> some View {
        VStack(spacing: 0) {
            if privatePresentation.copyNoticeSessionID == session.id {
                transcriptBar {
                    VStack(alignment: .leading, spacing: theme.metrics.spacing.xs) {
                        Label(AppLocalization.text("Transcript copied"), systemImage: "checkmark")
                            .font(theme.typography.bodyStrong)
                        Text(MobileTranscriptExportOptions(session).textCaution)
                            .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("transcript.copyNotice")
                }
            }
            if privatePresentation.audioExport.showsSign, privatePresentation.audioExport.sessionID == session.id {
                transcriptBar { MobileAudioExportSign { privatePresentation.audioExport.cancel() } }
            }
            if let message = playback.errorMessage {
                transcriptBar {
                    Text(AppLocalization.text(message)).font(theme.typography.caption).foregroundStyle(theme.palette.warning)
                }
            }
            if let words, let active = playback.activeSegmentID,
               let paragraph = words.paragraphs.first(where: { $0.segments.contains { $0.id == active } }) {
                transcriptBar {
                    VStack(spacing: 0) {
                        HStack(spacing: theme.metrics.spacing.sm) {
                            Text([MeetingTranscriptExporter.timestampText(paragraph.firstSegment.start.seconds),
                                  MeetingTranscriptExporter.captionLabel(for: paragraph, in: session, speakerNames: names,
                                    language: AppLocalization.language)]
                                .compactMap { $0 }.joined(separator: " · "))
                                .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            Button { playback.stop() } label: {
                                Image(systemName: "xmark").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                            }.buttonStyle(.borderless)
                                .accessibilityLabel(AppLocalization.text("Close audio player"))
                                .accessibilityIdentifier("transcript.player.close")
                        }
                        MeetingSegmentAudioPlayer(playback: playback, isLoading: playback.isLoading)
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("transcript.player")
                }
            }
            if let words { MobileTranscriptNotice(words: words) }
        }
    }

    private func transcriptBar(@ViewBuilder _ content: () -> some View) -> some View {
        content()
            .padding(.horizontal, pageInset).padding(.vertical, theme.metrics.spacing.sm)
            .frame(maxWidth: MobileMeetingPage.readingWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
            .background(theme.palette.toolbarBackground)
            .overlay(alignment: .top) { Divider() }
    }

    /// The same inline editor serves the roster and a fragment's resolved reading owner.
    /// Only the fragment-specific action opens the existing scoped attribution picker.
    private func participantEditor(_ speaker: MeetingSessionSpeaker, session: MeetingSession,
                                   draft: MeetingParticipantEditDraft,
                                   segments: [MeetingTranscriptSegment]? = nil) -> some View {
        MeetingParticipantInlineEditor(name: draft.name, isLocalUser: speaker.isLocalUser,
            save: { name in
                guard canCorrect(session) else { return }
                run(session: session) {
                    let updated = try await coordinator.renameSpeaker(sessionID: session.id, speakerID: speaker.id, to: name, expectedOwnership: session.profileOwnership ?? .guest)
                    acceptCommittedSession(updated)
                    if canPresent(session) { participantEdit = nil }
                }
            }, cancel: { participantEdit = nil }, designate: {
                guard canCorrect(session) else { return }
                run(session: session) {
                    let updated = try await coordinator.setLocalUserSpeaker(sessionID: session.id,
                        speakerID: speaker.isLocalUser ? nil : speaker.id, expectedOwnership: session.profileOwnership ?? .guest)
                    acceptCommittedSession(updated)
                    if canPresent(session) { participantEdit = nil }
                }
            }, reassign: segments.map { members in
                {
                    participantEdit = nil
                    speakerAssignment = MeetingSpeakerAssignmentDraft(session: session, segments: members)
                }
            })
            .id(draft.id)
            .disabled(!canCorrect(session))
    }

    private func transcriptParagraph(_ paragraph: MeetingTranscriptExporter.DisplayParagraph, of words: MobileTranscriptWords,
                                     session: MeetingSession, names: [SessionSpeakerID: String]) -> some View {
        let segment = paragraph.firstSegment
        // The reading projection can bridge an unresolved first fragment to its owner.
        // Style that same readable identity without changing the stored attribution.
        let presentation = MeetingTranscriptExporter.speakerPresentation(for: paragraph, in: session, speakerNames: names)
        let participant = presentation.participantID.flatMap { id in session.speakers.first { $0.id == id } }
        let isAudioExpanded = !playback.hasEnded && paragraph.segments.contains { $0.id == playback.activeSegmentID }
        return VStack(alignment: .leading, spacing: 0) {
            // Time and name share one line, one baseline and one size, in the live text's order.
            HStack(alignment: .firstTextBaseline, spacing: theme.metrics.spacing.md) {
                let time = Text(MeetingTranscriptExporter.timestampText(segment.start.seconds))
                    .font(theme.typography.caption).monospacedDigit()
                if session.hasFinalizedAudio && session.retention.audioDeletedAt == nil
                    || isStopped(session) && session.audioStorageMode == .retainedFiles {
                    // The time itself plays from this place.
                    Button {
                        if isAudioExpanded { playback.stop() }
                        else { play(session, words: words, track: segment.sourceTrackID, from: MeetingSpokenWords.start(of: paragraph)) }
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: theme.metrics.spacing.xs) {
                            Image(systemName: isAudioExpanded ? "stop.fill" : "play.fill")
                                .font(theme.typography.caption).imageScale(.small)
                            time
                        }
                        .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }.disabled(!coordinator.canMutateSession(session.id))
                        .accessibilityLabel(AppLocalization.text(isAudioExpanded ? "Close audio player" : "Audio"))
                        .accessibilityValue(MeetingTranscriptExporter.timestampText(segment.start.seconds))
                        .accessibilityIdentifier("transcript.audio.\(segment.id)")
                } else {
                    time.foregroundStyle(theme.palette.secondaryText)
                }
                if let label = MeetingTranscriptExporter.captionLabel(for: paragraph, in: session,
                    speakerNames: names, language: AppLocalization.language) {
                    Button {
                        if let participant {
                            participantEdit = MeetingParticipantEditDraft(sessionID: session.id,
                                speaker: participant, paragraphID: paragraph.id)
                        } else {
                            speakerAssignment = MeetingSpeakerAssignmentDraft(session: session, segments: paragraph.segments)
                        }
                    } label: {
                        Text(label)
                            .font(theme.typography.captionStrong)
                            .foregroundStyle(MeetingSpeakerPalette.labelColor(forSpeakerIndex: presentation.participantIndex,
                                theme: theme, colorScheme: colorScheme))
                            .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }.disabled(!canCorrect(session))
                        .accessibilityIdentifier("transcript.reassign.\(segment.id)")
                } else if !names.isEmpty {
                    Button {
                        speakerAssignment = MeetingSpeakerAssignmentDraft(session: session, segments: paragraph.segments)
                    } label: {
                        Text(AppLocalization.text("Change speaker")).font(theme.typography.captionStrong)
                            .frame(minHeight: 44).contentShape(Rectangle())
                    }.disabled(!canCorrect(session))
                        .accessibilityIdentifier("transcript.reassign.\(segment.id)")
                }
                Spacer(minLength: 0)
            }.buttonStyle(.borderless)
            if let participant, let draft = participantEdit, draft.sessionID == session.id,
               draft.speakerID == participant.id, draft.paragraphID == paragraph.id {
                participantEditor(participant, session: session, draft: draft, segments: paragraph.segments)
            }
            MobileTranscriptText(paragraph: paragraph, words: words, playback: playback, following: following, play: { start in
                guard coordinator.canMutateSession(session.id) else { return }
                play(session, words: words, track: segment.sourceTrackID, from: start)
            }) {
                guard coordinator.canCorrectTranscript(session.id) else { return }
                edit = MeetingEditDraft(session: session,
                    kind: paragraph.segments.count == 1 ? .segment(segment) : .paragraph(paragraph.segments),
                    text: paragraph.text)
            }
        }.accessibilityElement(children: .contain).accessibilityIdentifier("transcript.paragraph.\(paragraph.id)")
    }

    /// The sound goes on through the paragraphs to the end of the recording.
    private func play(_ session: MeetingSession, words: MobileTranscriptWords, track: MeetingAudioTrackID,
                      from start: MeetingSegmentPlaybackPlan.Start) {
        following.follow(playback)
        playback.play(session: session, trackID: track, places: MeetingSpokenWords.places(of: words.paragraphs), from: start)
    }

    /// The list is hidden during Stop. Once it opens, both the row and the page take progress
    /// directly from the coordinator. Reading the entire library for each stage delays saves
    /// on the same store. Keep the first read and the one after the result is saved.
    static func reloadsHistory(from previous: MeetingCoordinatorState, to state: MeetingCoordinatorState) -> Bool {
        if case .stopping = state { return false }
        if case let .processing(id, _) = previous, case .processing(id, _) = state { return false }
        return true
    }

    /// Success when capture ends normally and a warning when it ends early; nothing on restore.
    private static func captureEndFeedback(from previous: MeetingCoordinatorState, to state: MeetingCoordinatorState) -> SensoryFeedback? {
        switch previous {
        case .recording, .recordingDegraded, .stopping: break
        default: return nil
        }
        switch state {
        case .processing, .completed: return .success
        case .interrupted, .failed: return .warning
        default: return nil
        }
    }

    private func beginMeeting() {
        guard privateProfile.isPrivateDataVisible, PrivateProfileStorage.acceptsNewWork,
              let admission = privatePresentation.publications.admit() else { return }
        startFeedback += 1
        playback.stop()
        run {
            isStarting = true
            defer { isStarting = false }
            // The previous completed meeting stays in the list. A recovery offer is not resolved
            // here: the start resolves it once capture runs and restores it if the start fails.
            if case .completed = coordinator.state, coordinator.isQuiescent { try coordinator.resetForNewMeeting() }
            // Both surfaces use the same preparation, while retaining their original
            // profile admission across every suspension before capture.
            try await MobileMeetingRecordingActions.start(coordinator: coordinator,
                required: required, privacyActivation: privacyActivation, canStart: {
                    privatePresentation.publications.canPublish(admission)
                })
        }
    }

    private func run(_ kind: MobileMeetingOperations.Kind = .window, session: MeetingSession? = nil, requiresVisibleProfile: Bool = true,
                     _ operation: @escaping @MainActor () async throws -> Void) {
        guard (requiresVisibleProfile ? !isBusy : !isDomainBusy) else { return }
        let admission = privatePresentation.publications.admit()
        guard !requiresVisibleProfile || admission != nil else { return }
        if let session, !canPresent(session) { return }
        operations.start(kind) {
            if requiresVisibleProfile {
                guard let admission, privatePresentation.publications.canPublish(admission) else { return }
                if let session, !canPresent(session) { return }
            }
            do { try await operation() }
            catch {
                guard let admission, privatePresentation.publications.canPublish(admission) else { return }
                report(error)
            }
        }
    }

    /// The new title is on screen at once; saving it neither holds the window nor waits for it.
    private func rename(_ session: MeetingSession, to title: String) {
        guard let admission = privatePresentation.publications.admit(), canPresent(session),
              let typed = historySnapshot.showTitle(title, for: session.id) else { return }
        let started = operations.start(.recognition) {
            do {
                try await historySnapshot.saveTitle(typed) {
                    guard privatePresentation.publications.canPublish(admission), canPresent(session) else { throw CancellationError() }
                    let saved = try await coordinator.renameSession(sessionID: session.id, to: title, expectedOwnership: session.profileOwnership ?? .guest)
                    guard canPresent(saved) else { throw CancellationError() }
                    return saved
                }
            } catch {
                guard privatePresentation.publications.canPublish(admission) else { return }
                report(error)
            }
        }
        if started == nil { historySnapshot.dropTitle(typed) }
    }

    private func deleteMeeting(_ session: MeetingSession) async throws {
        playback.stop()
        try await MobileMeetingDeletionActions.delete(session, coordinator: coordinator, canDelete: { canPresent(session) })
        guard canPresent(session) else { return }
        historySnapshot.didDelete(session)
        if historyPath.contains(session.id) { historyPath.removeAll() }
        await refreshHistory()
    }

    private func runPrivate(_ operation: @escaping @MainActor (MobilePrivatePublicationTasks.Admission) async throws -> Void) {
        guard !isBusy else { return }
        privatePresentation.publications.start(report: report, operation: operation)
    }

    /// What the alert says. A cancelled action, such as a stopped download, is not an error.
    static func alertText(for failure: Error) -> String? {
        failure is CancellationError ? nil : AppLocalization.text(failure.localizedDescription)
    }

    private func report(_ failure: Error) {
        guard privateProfile.isPrivateDataVisible, let text = Self.alertText(for: failure) else { return }
        showMicrophoneSettings = false
        if let captureError = failure as? MeetingCaptureError, case .microphonePermissionDenied = captureError {
            showMicrophoneSettings = true
        }
        error = coordinator.currentSession?.isLocalContentConcealed == true
            ? AppLocalization.text("recording.protection.operationFailed")
            : text
        showError = true
    }
    private func acceptCommittedSession(_ session: MeetingSession) {
        guard canPresent(session) else { return }
        historySnapshot.applyCommitted(session)
    }
    private func refreshHistory(onEntry: Bool = false) async {
        guard !answersLink else {
            // The link can start or stop a recording while the list is covered.
            privatePresentation.initialHistory = nil
            return
        }
        let job = privatePresentation.publications.start(affectsBusy: false) { admission in
            let entry = onEntry && !historySnapshot.hasLoaded ? MobileHistoryEntry(coordinator) : nil
            let joining = entry != nil && entry == privatePresentation.initialHistory
            privatePresentation.initialHistory = entry
            if joining {
                await historySnapshot.refreshIfStale()
            } else {
                await historySnapshot.refresh()
            }
            guard privatePresentation.publications.canPublish(admission) else { return }
            privatePresentation.initialHistory = nil
            if let message = historySnapshot.errorMessage { error = message; showError = true; return }
            if let id = historyPath.last, !sessions.contains(where: { $0.id == id }),
               coordinator.currentSession?.id != id { historyPath.removeAll() }
        }
        await withTaskCancellationHandler { await job?.value } onCancel: { job?.cancel() }
    }
    /// A meeting restored as interrupted or failed is the coordinator's open recovery offer.
    /// Its page opens once on launch, so Retry is the first thing seen, as before. The launch
    /// retention sweep can keep the coordinator busy for a moment; the page waits up to 15 s.
    /// A link answered later starts this task again and must not take the person from their screen.
    private func openRestoredRecovery() async {
        guard !privatePresentation.offeredRecovery else { return }
        for _ in 0..<60 where !coordinator.isQuiescent {
            guard (try? await Task.sleep(nanoseconds: 250_000_000)) != nil else { return }
        }
        guard !privatePresentation.offeredRecovery else { return }
        privatePresentation.offeredRecovery = true
        // An Account page reopened across its own sign-in keeps priority over the restored offer.
        guard historyPath.isEmpty, settingsPath.last != .account, coordinator.isQuiescent, let session = coordinator.activeSession,
              session.state == .interrupted || session.state == .failed, canPresent(session) else { return }
        destination = .meetings
        historyPath = [session.id]
    }

    static func listsMicrophones(_ page: MobileSettingsDestination?) -> Bool { page == .recording || page == .participants }

    static func changesMicrophones(_ note: Notification) -> Bool {
        guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return false }
        return reason == .newDeviceAvailable || reason == .oldDeviceUnavailable
    }

    // The settings path survives a switch to Recordings. Starting a recording resolves the
    // preferred input independently, so only the visible settings page needs this snapshot.
    private var microphonePage: MobileSettingsDestination? {
        guard destination == .settings, !isStarting, coordinator.isQuiescent,
              privateProfile.isPrivateDataVisible, !privateProfile.isTransitioning else { return nil }
        return settingsPath.last
    }

    /// The recording as its page shows it. A corrected word stands there before it is saved, and nobody sends out
    /// what the screen no longer shows. The words hear of another change, such as a new name of a participant, only with
    /// the next reading of the text, so the newer recording counts.
    static func saved(_ session: MeetingSession, with words: MobileTranscriptWords?) async -> MeetingSession {
        guard let words, words.isText(of: session) else { return session }
        let corrected = await words.settle()
        return corrected.updatedAt > session.updatedAt ? corrected : session
    }

    private func copyTranscript(_ session: MeetingSession) {
        guard canPresent(session) else { return }
        runPrivate { admission in
            let session = await Self.saved(session, with: transcriptWords)
            guard privatePresentation.publications.canPublish(admission), canPresent(session) else { return }
            let output: MeetingSession
            if settings.meetingPIIRedactionRequested {
                let redactor = try settings.transcriptPrivacyRedactor(wrapping: privacy)
                try await redactor.prepareForMeeting()
                guard privatePresentation.publications.canPublish(admission) else { return }
                output = try await MeetingTranscriptPrivacyPolicy.redactedCopy(session: session, using: redactor)
            } else { output = session }
            guard privatePresentation.publications.canPublish(admission) else { return }
            UIPasteboard.general.string = MeetingTranscriptExporter.text(for: output, language: AppLocalization.language)
            copiedSessionID = session.id
            privatePresentation.copyNoticeSessionID = session.id
            let notice = MobileTranscriptExportOptions(session).textCaution
            AccessibilityNotification.Announcement(AppLocalization.text("Transcript copied") + ". " + notice).post()
            privatePresentation.publications.start(affectsBusy: false) { confirmation in
                try await Task.sleep(for: .seconds(2))
                guard privatePresentation.publications.canPublish(confirmation) else { return }
                if copiedSessionID == session.id { copiedSessionID = nil }
                try await Task.sleep(for: .seconds(6))
                guard privatePresentation.publications.canPublish(confirmation) else { return }
                if privatePresentation.copyNoticeSessionID == session.id, copiedSessionID == nil {
                    privatePresentation.copyNoticeSessionID = nil
                }
            }
        }
    }

    private func exportTranscript(_ session: MeetingSession, json: Bool) {
        guard canPresent(session) else { return }
        runPrivate { admission in
            let redactor = settings.meetingPIIRedactionRequested ? try settings.transcriptPrivacyRedactor(wrapping: privacy) : nil
            let session = await Self.saved(session, with: transcriptWords)
            guard let source = try await historySnapshot.storedSource(of: session, in: store) else { throw CocoaError(.fileNoSuchFile) }
            let fresh = source.session
            guard privatePresentation.publications.canPublish(admission), canPresent(fresh) else { return }
            let output: MeetingSession
            if let redactor {
                try await redactor.prepareForMeeting()
                guard privatePresentation.publications.canPublish(admission) else { return }
                output = try await MeetingTranscriptPrivacyPolicy.redactedCopy(session: fresh, using: redactor)
            } else { output = fresh }
            guard privatePresentation.publications.canPublish(admission) else { return }
            let data = json ? try MeetingTranscriptExporter.json(for: output) : Data(MeetingTranscriptExporter.text(for: output, language: AppLocalization.language).utf8)
            let payload = try MeetingSharePayload.transcript(data: data, title: output.title, fileExtension: json ? "json" : "txt")
            guard privatePresentation.publications.canPublish(admission) else { payload.cleanup(); return }
            share?.cleanup(); share = payload
        }
    }

    private func exportAudio(_ session: MeetingSession) {
        guard canPresent(session), !isBusy else { return }
        privatePresentation.audioExport.start(
            session.id,
            owner: session.profileOwnership ?? .guest,
            in: privatePresentation.publications,
            report: report
        ) { admission in
            let reading = MeetingAudioReading(session.id)
            defer { withExtendedLifetime(reading) {} }
            guard let source = try await historySnapshot.storedSource(of: session, in: store) else { throw CocoaError(.fileNoSuchFile) }
            let fresh = source.session
            guard canPresent(fresh),
                  fresh.retention.audioDeletedAt == nil, fresh.hasFinalizedAudio
            else { throw CocoaError(.fileNoSuchFile) }
            guard privatePresentation.publications.canPublish(admission) else { return }
            let payload = try await MeetingSharePayload.audio(session: fresh, directory: source.directory)
            let isItsTurn = await MobileAudioExport.turn(after: { privatePresentation.isOccupied }) {
                guard let saved = try? await historySnapshot.storedSource(of: session, in: store)?.session else { return false }
                return saved.retention.audioDeletedAt == nil
            }
            guard isItsTurn, privatePresentation.publications.canPublish(admission) else { payload.cleanup(); return }
            share?.cleanup(); share = payload
        }
    }

    private func exportProtectedTranscript(_ session: MeetingSession) {
        guard canPresent(session) else { return }
        runPrivate { admission in
            let session = await Self.saved(session, with: transcriptWords)
            guard let source = try await historySnapshot.storedSource(of: session, in: store) else { throw CocoaError(.fileNoSuchFile) }
            let fresh = source.session
            guard privatePresentation.publications.canPublish(admission), canPresent(fresh) else { return }
            let data = try await MeetingTranscriptExporter.protectedTranscriptJSONForSharing(for: fresh)
            guard privatePresentation.publications.canPublish(admission) else { return }
            let payload = try MeetingSharePayload.transcript(data: data, title: fresh.displayTitle, fileExtension: "json")
            guard privatePresentation.publications.canPublish(admission) else { payload.cleanup(); return }
            share?.cleanup(); share = payload
        }
    }
}


/// Two entrances to the same window can share its first read only while the
/// coordinator still describes the same recording and saved library.
@MainActor
private struct MobileHistoryEntry: Equatable {
    let state: MeetingCoordinatorState
    let recordings: Int
    let revision: Int

    init(_ coordinator: MeetingSessionCoordinator) {
        state = coordinator.state
        recordings = coordinator.recordingsBegun
        revision = coordinator.retentionSweepRevision
    }
}

/// Per-window private UI values and publication jobs. N2 owns profile selection;
/// this participant only retires transient readers/payloads before replacement.
@MainActor
private final class MobilePrivatePresentationState: ObservableObject, PrivateProfileTransitionParticipant {
    @Published var destination: MobileMeetingRoot.Destination = .meetings
    @Published var settingsPath: [MobileSettingsDestination] = []
    @Published var historyPath: [MeetingSessionID] = []
    @Published var copiedSessionID: MeetingSessionID?
    @Published var copyNoticeSessionID: MeetingSessionID?
    @Published var pichiShare: RecordingSharePresentation?
    @Published var exportRequest: MobileTranscriptExportRequest?
    @Published var search: String = ""
    @Published var error: String?
    @Published var showError: Bool = false
    @Published var showMicrophoneSettings: Bool = false
    @Published var edit: MeetingEditDraft?
    @Published var participantEdit: MeetingParticipantEditDraft?
    @Published var speakerAssignment: MeetingSpeakerAssignmentDraft?
    @Published var deletion: MobileRecordingConfirmation?
    @Published var share: MeetingSharePayload?
    @Published var transcriptWords: MobileTranscriptWords?
    @Published var stoppedText: MobileStoppedText?
    /// Read once, when the finished page opens. No view depends on it.
    var readingPlace: MobileReadingPlace?
    /// The restored recording has had its turn to open by itself.
    var offeredRecovery = false
    var initialHistory: MobileHistoryEntry?
    let publications: MobilePrivatePublicationTasks
    let audioExport = MobileAudioExport()
    /// Signing in or choosing a workspace from Account switches the private profile, which rebuilds
    /// this window's tree. The window's own scene storage carries only that route across it.
    var recordAccountRoute: ((Bool) -> Void)?
    private var cleanupTask: Task<Void, Never>?
    private var clearAfterJoin = false
    private var observers = Set<AnyCancellable>()

    init(profiles: PrivateProfileService = .shared) {
        publications = .visibleProfile(profiles)
        profiles.register(self)
        profiles.$isPrivateDataVisible.dropFirst().sink { [weak self] visible in
            if !visible { self?.invalidate() }
        }.store(in: &observers)
        profiles.$projectionRevision.dropFirst().sink { [weak self] _ in self?.invalidate() }
            .store(in: &observers)
        for change in [publications.objectWillChange, audioExport.objectWillChange] {
            change.sink { [weak self] in self?.objectWillChange.send() }.store(in: &observers)
        }
    }

    /// Something on the page is open or typed, and a share sheet would come over it.
    var isOccupied: Bool {
        edit != nil || participantEdit != nil || speakerAssignment != nil || deletion != nil || exportRequest != nil
            || pichiShare != nil || share != nil || showError
    }

    func invalidate() {
        clearAfterJoin = true
        offeredRecovery = false
        clear()
        retirePendingWork()
    }

    func retirePendingWork() {
        publications.cancel()
        copiedSessionID = nil
        copyNoticeSessionID = nil
        guard cleanupTask == nil else { return }
        cleanupTask = Task { @MainActor in
            await self.publications.cancelAndJoin()
            if self.clearAfterJoin { self.clear() }
            self.clearAfterJoin = false
            self.cleanupTask = nil
            self.publications.resume()
        }
    }

    func prepareForPrivateProfileTransition() async throws {
        recordAccountRoute?(destination == .settings && settingsPath.last == .account)
        invalidate()
        await cleanupTask?.value
    }


    private func clear() {
        initialHistory = nil
        // Retain the safe account host during its own service-driven concealment.
        // Private settings/history routes and all private values are still retired.
        if destination != .settings || settingsPath.last != .account {
            destination = .meetings; settingsPath = []
        }
        historyPath = []; search = ""
        copiedSessionID = nil; copyNoticeSessionID = nil; exportRequest = nil
        audioExport.cancel()
        edit = nil; participantEdit = nil; speakerAssignment = nil; deletion = nil
        share?.cleanup(); share = nil
        pichiShare = nil
        transcriptWords = nil
        stoppedText = nil; readingPlace = nil
        error = nil; showError = false; showMicrophoneSettings = false
    }
}

/// Only the paragraphs follow a corrected word, not the whole page.
private struct MeetingTranscriptParagraphs<Paragraph: View>: View {
    @ObservedObject var words: MobileTranscriptWords
    @ViewBuilder let paragraph: (MeetingTranscriptExporter.DisplayParagraph) -> Paragraph
    @Environment(\.theme) private var theme

    var body: some View {
        LazyVStack(alignment: .leading, spacing: theme.metrics.spacing.sm) { ForEach(words.paragraphs) { paragraph($0) } }
    }
}

/// Input discovery can temporarily change AVAudioSession's category. Tie it to the lifetime
/// of the visible picker and cancel obsolete reads when a link, screen or route replaces it.
struct MobileMicrophoneDiscovery: ViewModifier {
    let page: MobileSettingsDestination?
    @ObservedObject var asr: ASRService
    let microphones: @MainActor @Sendable () async throws -> MeetingMicrophoneCatalogSnapshot
    @Binding var snapshot: MeetingMicrophoneCatalogSnapshot
    let report: (Error) -> Void
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.mobileLinkAnswering) private var answersLink
    @State private var routeRevision: UInt = 0

    private struct Request: Equatable {
        let page: MobileSettingsDestination
        let routeRevision: UInt
    }

    private var request: Request? {
        // Voice enrollment owns the same audio lease as recording without starting a meeting.
        guard isEnabled, !answersLink, scenePhase == .active, asr.activeExclusiveActivity != .meeting,
              let page, MobileMeetingRoot.listsMicrophones(page) else { return nil }
        return Request(page: page, routeRevision: routeRevision)
    }

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
                .receive(on: DispatchQueue.main)) { note in
                // Ignore the category change caused by discovery itself.
                guard request != nil, MobileMeetingRoot.changesMicrophones(note) else { return }
                routeRevision &+= 1
            }
            .task(id: request) { [request] in
                guard let request, !Task.isCancelled, request == self.request else { return }
                do {
                    let inputs = try await microphones()
                    guard !Task.isCancelled, routeRevision == request.routeRevision else { return }
                    snapshot = inputs
                } catch {
                    guard !Task.isCancelled, routeRevision == request.routeRevision else { return }
                    report(error)
                }
            }
    }
}

/// Search appears once there is something to search; an empty first list shows only its hint.
private struct MeetingSearch: ViewModifier {
    let isAvailable: Bool
    @Binding var text: String

    func body(content: Content) -> some View {
        if isAvailable { content.searchable(text: $text, prompt: AppLocalization.text("Search recordings")) }
        else { content }
    }
}

/// A location identifies the tapped label so only that label expands, even when a
/// participant occurs in both the roster and several transcript fragments.
private struct MeetingParticipantEditDraft: Identifiable {
    let id = UUID()
    let sessionID: MeetingSessionID
    let speakerID: SessionSpeakerID
    let paragraphID: MeetingTranscriptSegmentID?
    let name: String

    init(sessionID: MeetingSessionID, speaker: MeetingSessionSpeaker, paragraphID: MeetingTranscriptSegmentID? = nil) {
        self.sessionID = sessionID; self.speakerID = speaker.id; self.paragraphID = paragraphID
        self.name = speaker.displayName
    }
}

private struct MeetingParticipantInlineEditor: View {
    let isLocalUser: Bool
    let save: (String) -> Void
    let cancel: () -> Void
    let designate: () -> Void
    let reassign: (() -> Void)?
    @Environment(\.theme) private var theme
    @State private var name: String
    @FocusState private var isNameFocused: Bool

    init(name: String, isLocalUser: Bool, save: @escaping (String) -> Void,
         cancel: @escaping () -> Void, designate: @escaping () -> Void, reassign: (() -> Void)?) {
        self._name = State(initialValue: name); self.isLocalUser = isLocalUser
        self.save = save; self.cancel = cancel; self.designate = designate; self.reassign = reassign
    }

    private var canSave: Bool { !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: theme.metrics.spacing.xs) {
            TextField(AppLocalization.text("Speaker name"), text: $name)
                .font(theme.typography.body)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .frame(minHeight: 44)
                .focused($isNameFocused)
                .submitLabel(.done)
                .onSubmit { if canSave { save(name) } }
                .accessibilityIdentifier("transcript.participant.name")
            HStack(spacing: theme.metrics.spacing.md) {
                Button { save(name) } label: {
                    Text(AppLocalization.text("Save")).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }.disabled(!canSave)
                    .accessibilityIdentifier("transcript.participant.save")
                Button(action: cancel) {
                    Text(AppLocalization.text("Cancel")).frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }.accessibilityIdentifier("transcript.participant.cancel")
            }.frame(minHeight: 44)
            Button(action: designate) {
                Text(AppLocalization.text(isLocalUser ? "Remove You designation" : "This is me"))
                    .frame(minWidth: 44, minHeight: 44, alignment: .leading).contentShape(Rectangle())
            }.accessibilityIdentifier("transcript.participant.\(isLocalUser ? "removeYou" : "markYou")")
            Text(AppLocalization.text("The You label applies only to this recording."))
                .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            if let reassign {
                Button(action: reassign) {
                    Text(AppLocalization.text("Change speaker")).frame(minWidth: 44, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }.accessibilityIdentifier("transcript.participant.changeSpeaker")
            }
        }.font(theme.typography.captionStrong)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("transcript.participant.editor")
            .onAppear { isNameFocused = true }
    }
}

struct MeetingEditDraft: Identifiable {
    enum Kind { case segment(MeetingTranscriptSegment), paragraph([MeetingTranscriptSegment]), title }
    let id = UUID()
    let session: MeetingSession
    let kind: Kind
    let text: String
}

private struct MeetingEditSheet: View {
    let draft: MeetingEditDraft
    let isBusy: Bool
    let cancel: () -> Void
    let save: (MeetingEditDraft.Kind, String) -> Void
    var body: some View {
        NavigationStack {
            if case .paragraph(let segments) = draft.kind {
                List {
                    MeetingTranscriptMemberLinks(segments: segments, identifierPrefix: "transcript.edit.fragment") { segment in
                        MeetingEditTextForm(kind: .segment(segment), text: segment.text, isBusy: isBusy, cancel: cancel, save: save)
                    }
                }.navigationTitle(AppLocalization.text("Transcript text"))
                    .accessibilityIdentifier("transcript.edit.fragments")
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button(AppLocalization.text("Cancel"), action: cancel) } }
            } else {
                MeetingEditTextForm(kind: draft.kind, text: draft.text, isBusy: isBusy, cancel: cancel, save: save)
            }
        }
    }
}

/// The reading paragraph keeps its original members for both text and speaker corrections.
/// Choosing a member never applies a change to another paragraph or participant's other turns.
private struct MeetingTranscriptMemberLinks<Destination: View>: View {
    let segments: [MeetingTranscriptSegment]
    let identifierPrefix: String
    @ViewBuilder let destination: (MeetingTranscriptSegment) -> Destination
    @Environment(\.theme) private var theme

    var body: some View {
        ForEach(segments.filter { !$0.text.isEmpty }) { segment in
            NavigationLink {
                destination(segment)
            } label: {
                VStack(alignment: .leading, spacing: theme.metrics.spacing.xs) {
                    Text(MeetingTranscriptExporter.timestampText(segment.start.seconds))
                        .font(theme.typography.codeCaption).foregroundStyle(theme.palette.secondaryText)
                    Text(segment.text).font(theme.typography.body)
                }.frame(minHeight: 44)
            }.accessibilityIdentifier("\(identifierPrefix).\(segment.id)")
        }
    }
}

private struct MeetingSpeakerAssignmentDraft: Identifiable {
    let id = UUID()
    let session: MeetingSession
    let segments: [MeetingTranscriptSegment]
}

private struct MeetingSpeakerAssignmentSheet: View {
    let draft: MeetingSpeakerAssignmentDraft
    let cancel: () -> Void
    let assign: ([MeetingTranscriptSegmentID], SessionSpeakerID) -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        NavigationStack {
            Group {
                if draft.segments.count > 1 {
                    List {
                        Section {
                            NavigationLink {
                                participantList(for: draft.segments)
                            } label: {
                                Label(AppLocalization.text("Whole fragment"), systemImage: "text.alignleft")
                                    .font(theme.typography.body)
                                    .frame(minHeight: 44)
                            }.accessibilityIdentifier("transcript.reassign.whole")
                        } footer: {
                            Text(AppLocalization.text("Change the speaker for this visible fragment only."))
                                .font(theme.typography.caption)
                        }
                        Section(AppLocalization.text("Individual words or parts")) {
                            MeetingTranscriptMemberLinks(segments: draft.segments, identifierPrefix: "transcript.reassign.fragment") { segment in
                                // The rows a corrected phrase left empty were said by the same person.
                                participantList(for: [segment] + draft.segments.drop { $0.id != segment.id }.dropFirst().prefix { $0.text.isEmpty })
                            }
                        }
                    }
                    .navigationTitle(AppLocalization.text("Change speaker"))
                    .accessibilityIdentifier("transcript.reassign.scope")
                } else {
                    participantList(for: draft.segments)
                }
            }.toolbar { cancellation }
        }
    }

    private func participantList(for segments: [MeetingTranscriptSegment]) -> some View {
        List {
            Section {
                // Corrections can restore an active identity with no readable fragments yet.
                ForEach(draft.session.activeSpeakers) { speaker in
                    Button {
                        assign(segments.map(\.id), speaker.id)
                    } label: {
                        Text(MeetingTranscriptExporter.speakerDisplayName(speaker, language: AppLocalization.language))
                            .font(theme.typography.body)
                            .foregroundStyle(theme.palette.primaryText)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    }.buttonStyle(.automatic)
                        .accessibilityIdentifier("transcript.reassign.target.\(speaker.id)")
                }
            } footer: {
                Text(AppLocalization.text("Only the selected text changes speaker. Other fragments keep their speakers."))
                    .font(theme.typography.caption)
            }
        }
        .navigationTitle(AppLocalization.text("Select a speaker"))
        .accessibilityIdentifier("transcript.reassign.targets")
    }

    @ToolbarContentBuilder private var cancellation: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button(AppLocalization.text("Cancel"), action: cancel)
        }
    }
}

private struct MeetingEditTextForm: View {
    let kind: MeetingEditDraft.Kind
    /// Another action still runs: Save waits, so the typed text is never dropped.
    let isBusy: Bool
    let cancel: () -> Void
    let save: (MeetingEditDraft.Kind, String) -> Void
    @Environment(\.theme) private var theme
    @State private var text: String
    private let original: String
    init(kind: MeetingEditDraft.Kind, text: String, isBusy: Bool, cancel: @escaping () -> Void,
         save: @escaping (MeetingEditDraft.Kind, String) -> Void) {
        self.kind = kind; self.isBusy = isBusy; self.cancel = cancel; self.save = save; self._text = State(initialValue: text)
        self.original = text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    /// Saving an unchanged default name would store it as a fixed title without the start.
    private var canSave: Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed != original
    }
    var body: some View {
        TextEditor(text: $text).font(theme.typography.body).padding().accessibilityIdentifier("transcript.edit.text")
            .navigationTitle(AppLocalization.text("Edit"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(AppLocalization.text("Cancel"), action: cancel) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalization.text("Save")) { save(kind, text) }
                        .disabled(!canSave || isBusy)
                }
            }
    }
}

extension MeetingSession {
    /// Retain the capture band's existing policy: hide only its generic in-room label.
    var hasDistinctMobileTitle: Bool {
        automaticTitle != nil || defaultTitleBase == nil || mode != .inRoom
    }

    /// Mobile capture and rename views share the canonical date-free title renderer.
    var mobileTitle: String { displayTitle }

    /// Whether the page has words to show, copy or export. Echo is in none of them.
    var hasTranscriptText: Bool {
        transcriptSegments.contains { !$0.isEcho && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// Why a finished recording has no text, as a string key. Nil with text or while it is still arriving.
    var missingTranscriptReason: String? {
        guard state == .completed, !hasTranscriptText else { return nil }
        if retention.audioDeletedAt != nil { return "No transcript text is available. The captured audio has been deleted." }
        return hasFinalizedAudio ? "Your captured audio is preserved"
            : "There is no transcript text or saved audio available for this recording."
    }

    /// Until processing ends the text is still arriving, so a gap is not yet a missing part.
    var showsIncompleteTranscriptNotice: Bool { state == .completed && hasIncompleteTranscriptCoverage }
}

/// What the list and the recovery page say about a meeting that has no result yet. A meeting whose
/// transcription waits its turn is saved as interrupted, but it continues by itself.
enum MobileMeetingStatus {
    static func listed(_ session: MeetingSession, isWaiting: Bool) -> String? {
        if isWaiting { return "Waiting" }
        switch session.state {
        case .completed: return nil
        case .failed: return "Failed"
        case .interrupted: return "Interrupted"
        case .processing: return "Processing"
        case .stopping: return "Finishing recording…"
        case .preparing, .recording, .recordingDegraded: return "Recording"
        }
    }

    static func recoveryTitle(_ session: MeetingSession, isWaiting: Bool) -> String {
        if isWaiting { return "Waiting" }
        if session.stoppedRecordingByItself { return "Recording stopped" }
        return session.state == .interrupted ? "Transcription was interrupted" : "Transcription failed"
    }
}
