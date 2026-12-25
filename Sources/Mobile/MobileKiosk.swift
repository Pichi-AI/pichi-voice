import SwiftUI
import UIKit

/// Both entry points use the same preparation and immutable configuration operation.
enum MobileMeetingRecordingActions {
    @MainActor static func start(coordinator: MeetingSessionCoordinator,
                                 required: MobileRequiredResources,
                                 privacyActivation: MobilePrivacyActivation,
                                 settings: SettingsStore = .shared,
                                 details: MobileLocalAPI.RecordingDetails = .init(),
                                 waitsForModels: Bool = true,
                                 mayAskForLocationAccess: Bool = true,
                                 canStart: @MainActor () -> Bool = { true }) async throws {
        guard !Task.isCancelled && canStart() else { throw CancellationError() }
        // A start link does not wait for the setup job when the models are on disk: it checks every
        // file again, and the coordinator checks what this recording needs on its own.
        if waitsForModels {
            try await required.prepare(modelID: settings.selectedSpeechModel.rawValue)
        } else if required.isPreparing {
            // A preparation under way (the one of a launch) holds the models a recording takes: it is
            // waited for, and with the models on disk its failure does not refuse the recording.
            try? await required.prepare(modelID: settings.selectedSpeechModel.rawValue)
        }
        guard !Task.isCancelled && canStart() else { throw CancellationError() }
        try await privacyActivation.waitUntilReadyIfRequested()
        guard !Task.isCancelled && canStart() else { throw CancellationError() }
        // The shared in-room default title, which the catalog calls Recording on iPhone and iPad.
        // A title another app supplies through the Local API is the recording's own name.
        var configuration = try await coordinator.defaultConfiguration(mode: .inRoom,
            title: details.title ?? AppLocalization.text("In-room meeting"))
        if details.title != nil { configuration.timestampDefaultTitle = false }
        configuration.locationName = details.location
        configuration.externalID = details.externalID
        if !mayAskForLocationAccess { configuration.mayAskForLocationAccess = false }
        guard !Task.isCancelled && canStart() else { throw CancellationError() }
        // A new meeting over an interrupted or failed one starts as Record Again: the old meeting
        // is resolved once capture runs, so its offer stops reopening, and stays if the start fails.
        if let offer = coordinator.activeSession, offer.state == .interrupted || offer.state == .failed {
            _ = try await coordinator.recordAgain(from: offer.id, configuration: configuration)
        } else {
            _ = try await coordinator.startRecording(configuration: configuration)
        }
    }
}

/// The operator surface uses the ordinary recording and voice-profile owners while
/// leaving administrative configuration, transcripts, history and exports outside its tree.
struct MobileKioskRoot: View {
    @ObservedObject var coordinator: MeetingSessionCoordinator
    @ObservedObject var required: MobileRequiredResources
    @ObservedObject var privacyActivation: MobilePrivacyActivation
    @ObservedObject var access: MobileKioskAccess
    @StateObject private var voice: MeetingOwnerVoiceEnrollmentModel
    @Environment(\.theme) private var theme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var isBusy = false
    @State private var showSettings = false
    @State private var showUnlock = false
    @State private var recordingError = false
    @State private var checkedEntry = false
    @State private var showVoiceWelcome = false
    @State private var voiceOfferExpired = false
    @State private var awakeToken: UUID?

    init(coordinator: MeetingSessionCoordinator, required: MobileRequiredResources,
         privacyActivation: MobilePrivacyActivation, access: MobileKioskAccess,
         audioArbiter: any MeetingAudioActivityArbitrating,
         voiceProfileService: MeetingOwnerVoiceProfileService = .shared) {
        self.coordinator = coordinator; self.required = required
        self.privacyActivation = privacyActivation; self.access = access
        _voice = StateObject(wrappedValue: MeetingOwnerVoiceEnrollmentModel(
            audioArbiter: audioArbiter, service: voiceProfileService))
    }

    private var compactHeight: Bool { verticalSizeClass == .compact }
    private var status: String {
        if !access.isAvailable {
            return "Administrator access is unavailable. Try again after unlocking the device."
        }
        if recordingError { return Self.recordingFailed }
        return Self.recordingStatus(of: coordinator, isBusy: isBusy)
    }

    private static let recordingFailed = "Recording could not be completed. Contact your administrator."

    /// While a call or another app holds the microphone the operator reads the same words as on
    /// the ordinary recording screen and the Lock Screen. A meeting that failed stays reported while
    /// earlier ones are finished, until the next recording: no other page here would say so.
    static func recordingStatus(of coordinator: MeetingSessionCoordinator, isBusy: Bool) -> String {
        if coordinator.isRecording, coordinator.isCapturePaused { return "Recording paused" }
        if !isBusy, coordinator.waitingProcessing.passedFailureID != nil { return recordingFailed }
        return status(state: coordinator.state, isBusy: isBusy,
                      isWaiting: { coordinator.waitingProcessing.contains($0) })
    }

    /// A transcription put aside for the next recording leaves its meeting interrupted, but nothing is
    /// wrong with it: the next recording is being prepared, or the meeting waits to be finished.
    static func status(state: MeetingCoordinatorState, isBusy: Bool, isWaiting: (MeetingSessionID) -> Bool) -> String {
        switch state {
        case .recording, .recordingDegraded: return "Recording"
        case .preparing: return "Preparing recording…"
        case .stopping, .processing: return "Finishing recording…"
        case .completed: return "Recording saved"
        case let .interrupted(id) where isWaiting(id): return isBusy ? "Preparing recording…" : "Finishing recording…"
        case .failed, .interrupted: return "Recording was interrupted. Contact your administrator."
        case .idle: return isBusy ? "Preparing recording…" : "Ready to record"
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if !checkedEntry {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if showVoiceWelcome {
                    voiceWelcome
                } else {
                    recorder
                }
            }
            .background(theme.palette.windowBackground)
            .foregroundStyle(theme.palette.primaryText)
            .navigationTitle(AppBrand.meetingName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if checkedEntry && !showVoiceWelcome {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { showSettings = true } label: {
                            Label(AppLocalization.text("Settings"), systemImage: "gearshape")
                        }.accessibilityIdentifier("kiosk.settings.open")
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if checkedEntry && !showVoiceWelcome { recordingControls }
            }
        }
        .accessibilityIdentifier("kiosk.root")
        .sheet(isPresented: $showSettings) {
            MobileKioskVoiceSettings(voice: voice, coordinator: coordinator) {
                showSettings = false
            } openAdministrator: {
                showUnlock = true
            }
            .sheet(isPresented: $showUnlock) { MobileKioskUnlock(access: access) }
            .interactiveDismissDisabled(voice.isBusy)
        }
        .task {
            await coordinator.ensureRestored()
            do {
                // Consume before the asynchronous profile read: a relaunch never repeats
                // this entry's offer, even if the user closes the app on this question.
                if try access.claimVoiceWelcome() {
                    await voice.refresh()
                    try Task.checkCancellation()
                    showVoiceWelcome = !voice.hasProfile && !voiceOfferExpired && scenePhase != .background
                }
                checkedEntry = true
            } catch is CancellationError {
                return
            } catch {
                // The access owner has already failed closed. Only its recovery entry
                // remains reachable, with recording disabled until storage is available.
                checkedEntry = true
            }
        }
        .onChange(of: coordinator.state) { _, _ in updateAwake() }
        .onChange(of: scenePhase) { _, phase in
            updateAwake()
            if phase != .active { showUnlock = false }
            if phase == .background {
                voiceOfferExpired = true
                showVoiceWelcome = false
                voice.cancel(); showSettings = false
            }
        }
        .onAppear { updateAwake() }
        .onDisappear { voice.cancel(); releaseAwake() }
    }

    private var voiceWelcome: some View {
        ScrollView {
            VStack(spacing: theme.metrics.spacing.xxl) {
                Image(systemName: "person.wave.2")
                    .font(theme.typography.titleIcon).foregroundStyle(theme.palette.accentText)
                    .accessibilityHidden(true)
                Text(AppLocalization.text("Would you like to set up your voice?"))
                    .font(theme.typography.title).multilineTextAlignment(.center)
                Text(AppLocalization.text("Set up your voice so matching speech is labelled You in future recordings. The voice profile stays on this device."))
                    .font(theme.typography.body).foregroundStyle(theme.palette.secondaryText)
                    .multilineTextAlignment(.center)
                VStack(spacing: theme.metrics.spacing.md) {
                    Button {
                        showVoiceWelcome = false; showSettings = true
                    } label: {
                        Text(AppLocalization.text("Set up my voice"))
                            .foregroundStyle(theme.palette.accentForeground)
                            .frame(maxWidth: .infinity, minHeight: 48)
                    }.buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("kiosk.voiceWelcome.setup")
                    Button(AppLocalization.text("Not now")) { showVoiceWelcome = false }
                        .buttonStyle(.bordered).accessibilityIdentifier("kiosk.voiceWelcome.skip")
                }
            }
            .padding(24).frame(maxWidth: 632)
            .frame(maxWidth: .infinity)
            .padding(.top, compactHeight ? 12 : 48)
        }.accessibilityIdentifier("kiosk.voiceWelcome")
    }

    private var recorder: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: theme.metrics.spacing.xxl) {
                    HStack {
                        Label(AppLocalization.text(status),
                              systemImage: coordinator.isCapturePaused ? "pause.circle.fill"
                                  : coordinator.isRecording ? "record.circle.fill" : "mic")
                            .font(theme.typography.bodyStrong)
                            .foregroundStyle(coordinator.isRecording ? theme.palette.readableText(.red) : theme.palette.primaryText)
                            .accessibilityIdentifier("kiosk.status")
                        Spacer(minLength: 12)
                        if coordinator.isRecording || !coordinator.isQuiescent {
                            TimelineView(.periodic(from: .now, by: 1)) { _ in
                                Text(MeetingTranscriptExporter.timestampText(coordinator.elapsedTime))
                                    .font(theme.typography.title).monospacedDigit()
                                    .accessibilityIdentifier("kiosk.timer")
                            }
                        }
                    }
                    Spacer(minLength: compactHeight ? 0 : 24)
                    AudioWaveformBars(color: coordinator.isRecording ? theme.palette.readableText(.red) : theme.palette.accent, barCount: 7,
                        barWidth: horizontalSizeClass == .regular ? 20 : 12,
                        barSpacing: horizontalSizeClass == .regular ? 14 : 10, minHeight: 8,
                        maxHeight: compactHeight ? 64 : horizontalSizeClass == .regular ? 216 : 144,
                        level: { CGFloat(coordinator.trackHealth[.microphone]?.level ?? 0) },
                        noiseThreshold: 0.02, isAnimating: coordinator.isRecording && !coordinator.isCapturePaused,
                        isIdleWaveEnabled: false)
                        .foregroundStyle(coordinator.isRecording ? theme.palette.readableText(.red) : theme.palette.accent)
                        .frame(maxWidth: .infinity, minHeight: compactHeight ? 80 : horizontalSizeClass == .regular ? 248 : 176)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(AppLocalization.text("Microphone"))
                        .accessibilityIdentifier("kiosk.waveform")
                    Spacer(minLength: compactHeight ? 0 : 24)
                }
                .padding(compactHeight ? 12 : 24)
                .frame(maxWidth: 1000, minHeight: geometry.size.height)
                .frame(maxWidth: .infinity)
            }
        }
    }

    @ViewBuilder private var recordingControls: some View {
        Group {
            if coordinator.isRecording {
                Button { stop() } label: {
                    Label(AppLocalization.text("Stop Recording"), systemImage: "stop.fill")
                        .foregroundStyle(theme.palette.foreground(on: .red))
                        .frame(maxWidth: .infinity, minHeight: 48)
                }.buttonStyle(.borderedProminent).tint(.red)
                    .disabled(isBusy).accessibilityIdentifier("kiosk.stop")
            } else if coordinator.canStartNewRecording && !isBusy {
                Button { start() } label: {
                    Label(AppLocalization.text("Start Recording"), systemImage: "record.circle")
                        .foregroundStyle(theme.palette.accentForeground)
                        .frame(maxWidth: .infinity, minHeight: 48)
                }.buttonStyle(.borderedProminent)
                    .disabled(!access.isAvailable || voice.isBusy)
                    .accessibilityIdentifier("kiosk.start")
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 48)
                    .accessibilityIdentifier("kiosk.progress")
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 12)
        .background(theme.palette.toolbarBackground)
    }

    private func start() {
        guard !voice.isBusy else { return }
        let profiles = PrivateProfileService.shared
        let profile = PrivateProfileStorage.current
        let revision = profiles.projectionRevision
        let canStart: @MainActor () -> Bool = {
            !Task.isCancelled && access.isEnabled && profiles.isPrivateDataVisible
                && !profiles.isTransitioning && profiles.projectionRevision == revision
                && PrivateProfileStorage.acceptsNewWork
                && PrivateProfileStorage.current == profile && PrivateProfileStorage.isReadable(profile)
        }
        run {
            guard canStart() else { throw CancellationError() }
            if case .completed = coordinator.state, coordinator.isQuiescent { try coordinator.resetForNewMeeting() }
            try await MobileMeetingRecordingActions.start(coordinator: coordinator,
                required: required, privacyActivation: privacyActivation, canStart: canStart)
        }
    }

    /// Transcription goes on without the operator, who may already record the next meeting.
    private func stop() {
        guard !isBusy else { return }
        recordingError = false
        Task { @MainActor in
            do { _ = try await coordinator.stopAndTranscribe() }
            catch { if !coordinator.hasPendingStart, !coordinator.isRecording { recordingError = true } }
        }
    }
    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !isBusy else { return }
        isBusy = true; recordingError = false
        Task { @MainActor in
            defer { isBusy = false }
            do { try await operation() } catch { recordingError = true }
        }
    }
    private func updateAwake() {
        if scenePhase == .active && coordinator.isRecording {
            if awakeToken == nil { awakeToken = MobileScreenAwakeRegistry.shared.acquire() }
        } else { releaseAwake() }
    }
    private func releaseAwake() {
        if let token = awakeToken {
            awakeToken = nil; MobileScreenAwakeRegistry.shared.release(token)
        }
    }
}

/// The operator can manage only their own voice. The shared enrollment transaction
/// remains alive in the root while cancellation drains and hands the audio lease back.
private struct MobileKioskVoiceSettings: View {
    @ObservedObject var voice: MeetingOwnerVoiceEnrollmentModel
    @ObservedObject var coordinator: MeetingSessionCoordinator
    let close: () -> Void
    let openAdministrator: () -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        NavigationStack {
            Form {
                Section(AppLocalization.text("My voice")) {
                    MeetingOwnerVoiceSettingsContent(model: voice, microphone: nil)
                        .disabled(!coordinator.isQuiescent)
                    if !coordinator.isQuiescent {
                        Text(AppLocalization.text("Finish the current recording or transcription before setting up your voice."))
                            .font(theme.typography.caption).foregroundStyle(theme.palette.secondaryText)
                    }
                }
                Section {
                    Button(action: openAdministrator) {
                        Label(AppLocalization.text("Administrator"), systemImage: "lock.shield")
                    }.disabled(voice.isBusy).accessibilityIdentifier("kiosk.admin")
                }
            }
            .navigationTitle(AppLocalization.text("Settings"))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalization.text("Done"), action: close)
                        .disabled(voice.isBusy).accessibilityIdentifier("kiosk.settings.done")
                }
            }
        }.accessibilityIdentifier("kiosk.limitedSettings")
    }
}

struct MobileKioskSettings: View {
    @ObservedObject var access: MobileKioskAccess
    let canEnable: Bool
    @Environment(\.theme) private var theme
    @Environment(\.scenePhase) private var scenePhase
    @State private var password = ""
    @State private var confirmation = ""
    @State private var error: String?
    @FocusState private var focusedField: PasswordField?
    private enum PasswordField: Hashable { case password, confirmation }

    var body: some View {
        Form {
            // What the mode is comes first; what to check before turning it on is the footer.
            Section {
                Text(AppLocalization.text("Only recording stays available: start, stop and your own voice setup. Recordings, transcripts and settings open with the administrator password."))
            } footer: {
                MobileSettingsFooter(AppLocalization.text("For a shared device in a meeting room. Recording and storage settings can't be changed in restricted mode, so check them first."))
            }
            Section {
                SecureField(AppLocalization.text(access.hasPassword ? "Current password" : "Password"), text: $password,
                            prompt: Text(AppLocalization.text(access.hasPassword ? "Current password" : "Password"))
                                .foregroundStyle(theme.palette.secondaryText))
                    .textContentType(access.hasPassword ? .password : .newPassword)
                    .focused($focusedField, equals: .password)
                    .submitLabel(access.hasPassword ? .done : .next)
                    .onSubmit { focusedField = access.hasPassword ? nil : .confirmation }
                    .accessibilityIdentifier("kiosk.password")
                if !access.hasPassword {
                    SecureField(AppLocalization.text("Confirm password"), text: $confirmation,
                                prompt: Text(AppLocalization.text("Confirm password"))
                                    .foregroundStyle(theme.palette.secondaryText))
                        .textContentType(.newPassword).accessibilityIdentifier("kiosk.confirmation")
                        .focused($focusedField, equals: .confirmation)
                        .submitLabel(.done).onSubmit { focusedField = nil }
                }
                if let error {
                    Text(error).foregroundStyle(theme.palette.primaryText)
                        .accessibilityIdentifier("kiosk.passwordError")
                }
            } header: {
                Text(AppLocalization.text("Administrator password"))
            } footer: {
                MobileSettingsFooter(AppLocalization.text("Use a password with 6 to 128 characters."))
            }
            .disabled(access.isBusy)
            Section {
                Button(AppLocalization.text("Enable restricted mode")) {
                    guard canEnable else { return }
                    Task { @MainActor in
                        do {
                            try await access.enable(password: password, confirmation: confirmation)
                            password = ""; confirmation = ""
                        }
                        catch { self.error = error.localizedDescription }
                    }
                }.disabled(!canEnable || access.isBusy).accessibilityIdentifier("kiosk.enable")
            } footer: {
                MobileSettingsFooter(
                    AppLocalization.text("The password is required to restore full access. Restricted access stays enabled after restarting the app."),
                    AppLocalization.text("To keep the device in this app, also enable Guided Access in iPad or iPhone settings."))
            }
            .disabled(access.isBusy)
        }
        .mobileSettingsPage()
        .navigationTitle(AppLocalization.text("Restricted mode"))
        .accessibilityIdentifier("kiosk.settings")
        .toolbar {
            if focusedField != nil {
                ToolbarItem(placement: .confirmationAction) {
                    Button(AppLocalization.text("Done")) { focusedField = nil }
                        .accessibilityIdentifier("kiosk.keyboardDone")
                }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { password = ""; confirmation = "" }
        }
    }
}

private struct MobileKioskUnlock: View {
    @ObservedObject var access: MobileKioskAccess
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @Environment(\.scenePhase) private var scenePhase
    @State private var password = ""
    @State private var error: String?
    @FocusState private var passwordFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                SecureField(AppLocalization.text("Administrator password"), text: $password,
                            prompt: Text(AppLocalization.text("Administrator password"))
                                .foregroundStyle(theme.palette.secondaryText))
                    .textContentType(.password).accessibilityIdentifier("kiosk.unlockPassword")
                    .focused($passwordFocused).submitLabel(.done)
                    .onSubmit { passwordFocused = false }
                if let error {
                    Text(error).accessibilityIdentifier("kiosk.passwordError")
                }
                Button(AppLocalization.text("Unlock")) {
                    Task { @MainActor in
                        do { try await access.unlock(password: password); dismiss() }
                        catch { self.error = error.localizedDescription }
                        password = ""
                    }
                }.accessibilityIdentifier("kiosk.unlockConfirm")
            }
            .disabled(access.isBusy)
            .navigationTitle(AppLocalization.text("Administrator"))
            .toolbar {
                if passwordFocused {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(AppLocalization.text("Done")) { passwordFocused = false }
                            .accessibilityIdentifier("kiosk.keyboardDone")
                    }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button(AppLocalization.text("Cancel")) { dismiss() }
                        .disabled(access.isBusy).accessibilityIdentifier("kiosk.unlockCancel")
                }
            }
        }.interactiveDismissDisabled(access.isBusy)
            .accessibilityIdentifier("kiosk.unlock")
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { password = ""; dismiss() }
            }
    }
}
