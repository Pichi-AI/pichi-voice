import Combine
import SwiftUI

/// The platform Settings screens and mobile setup share this transaction. Only the microphone
/// identity and existing application audio arbiter are supplied by their hosts.
struct MeetingOwnerVoiceSettingsContent: View {
    /// Settings shows the status, explanation and actions together. Setup explains the step in its
    /// own title and keeps the actions in its fixed footer, so only the text and progress stay here.
    enum Layout { case settings, setup }

    let microphone: MeetingMicrophoneIdentity?
    let layout: Layout
    @Environment(\.theme) private var theme
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model: MeetingOwnerVoiceEnrollmentModel

    init(audioArbiter: any MeetingAudioActivityArbitrating, microphone: MeetingMicrophoneIdentity?) {
        self.init(model: MeetingOwnerVoiceEnrollmentModel(audioArbiter: audioArbiter), microphone: microphone)
    }

    /// A restricted or setup host observes the same transaction to keep recording and dismissal
    /// unavailable until microphone cancellation and resource handback have joined.
    init(model: MeetingOwnerVoiceEnrollmentModel, microphone: MeetingMicrophoneIdentity?, layout: Layout = .settings) {
        self.microphone = microphone
        self.layout = layout
        self._model = StateObject(wrappedValue: model)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.md) {
            if self.layout == .settings {
                Label(AppLocalization.text(self.model.hasProfile ? "Your voice is saved" : "Your voice is not set up"),
                      systemImage: self.model.hasProfile ? "person.crop.circle.badge.checkmark" : "person.wave.2")
                    .font(self.theme.typography.bodyStrong)
                    .foregroundStyle(self.model.hasProfile ? self.theme.palette.success : self.theme.palette.primaryText)
                    .accessibilityIdentifier("ownerVoice.status")
                Text(AppLocalization.text("Set up your voice so matching speech is labelled You in future meetings. The voice profile stays on this device."))
                    .font(self.theme.typography.bodySmall)
                    .foregroundStyle(self.theme.palette.secondaryText)
            }
            if self.layout == .setup || self.model.phase == .recording || self.model.phase == .ready || !self.model.hasProfile {
                if self.model.phase == .idle && !self.model.hasProfile {
                    Text(AppLocalization.text("Read aloud at a natural pace for 15 to 20 seconds. The audio stays in memory; after checking, only your voice profile is saved on this device."))
                        .font(self.theme.typography.caption)
                        .foregroundStyle(self.theme.palette.secondaryText)
                }
                Text(AppLocalization.text("Today I am setting up my voice for meeting transcripts. I speak at a natural pace and keep the microphone at a comfortable distance. This sample helps the app distinguish my voice from other people. I can remove my voice profile in Settings at any time."))
                    .font(self.theme.typography.body)
                    .foregroundStyle(self.theme.palette.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(self.theme.metrics.spacing.md)
                    .background(self.theme.palette.secondaryText.opacity(0.06), in: RoundedRectangle(cornerRadius: self.theme.metrics.corners.sm))
                    .accessibilityIdentifier("ownerVoice.readingPrompt")
            }
            if self.model.phase == .recording {
                HStack(spacing: self.theme.metrics.spacing.md) {
                    // The same live level as a recording meeting.
                    AudioWaveformBars(color: self.theme.palette.accent, barCount: 7, barWidth: 3, barSpacing: 3,
                        minHeight: 3, maxHeight: 24, level: { CGFloat(min(1, self.model.level * 5)) }, noiseThreshold: 0.02,
                        isAnimating: true, isIdleWaveEnabled: false)
                        .frame(width: 45, height: 26).accessibilityHidden(true)
                    ProgressView(value: self.model.seconds, total: MeetingOwnerVoiceEnrollmentCapture.maximumSeconds)
                        .accessibilityLabel(AppLocalization.text("Voice sample duration"))
                }
                Text(Duration.seconds(self.model.seconds).formatted(.time(pattern: .minuteSecond)))
                    .font(self.theme.typography.caption).monospacedDigit()
                    .accessibilityIdentifier("ownerVoice.duration")
            } else if self.model.phase == .preparing || self.model.phase == .checking || self.model.phase == .saving {
                ProgressView(AppLocalization.text(self.model.phase == .checking ? "Checking voice sample…" : self.model.phase == .saving ? "Saving…" : "Preparing microphone…"))
            } else if self.model.phase == .ready {
                Label(AppLocalization.text("Voice sample is ready. Save to use it in future meetings."), systemImage: "checkmark.circle")
                    .font(self.theme.typography.bodySmall)
            } else if self.layout == .setup && self.model.hasProfile {
                Label(AppLocalization.text("Your voice is saved"), systemImage: "checkmark.circle.fill")
                    .font(self.theme.typography.bodyStrong).foregroundStyle(self.theme.palette.success)
                    .accessibilityIdentifier("ownerVoice.status")
            }
            if let error = self.model.error {
                FluidWarningLabel(error)
                    .accessibilityIdentifier("ownerVoice.error")
            }
            if self.layout == .settings {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: self.theme.metrics.spacing.md) { self.actions }
                    VStack(alignment: .leading, spacing: self.theme.metrics.spacing.sm) { self.actions }
                }
                .ownerVoiceAction()
                #if os(iOS)
                .controlSize(.large)
                #endif
                #if os(macOS)
                FluidHairline()
                MeetingZoomOwnNamesSettings()
                #endif
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings.ownerVoice")
        .task { await self.model.refresh() }
        .onDisappear { self.model.cancelIfVisible() }
        .onChange(of: self.scenePhase) { _, phase in
            // System permission prompts temporarily make the scene inactive.
            if phase == .background { self.model.cancel() }
        }
    }

    /// iOS keeps the accent fill, so a prominent label takes the theme's ink for it, like Start Recording.
    /// macOS greys prominent buttons in an inactive window and keeps choosing its own label color.
    @ViewBuilder private func prominent(_ label: Text) -> some View {
        #if os(iOS)
        label.foregroundStyle(self.theme.palette.accentForeground)
        #else
        label
        #endif
    }

    @ViewBuilder private var actions: some View {
        if self.model.phase == .recording {
            // Once the sample is long enough, finishing becomes the clear next step.
            if self.model.seconds >= MeetingOwnerVoiceEnrollmentCapture.recommendedSeconds {
                Button { self.model.finishRecording() } label: {
                    self.prominent(Text(AppLocalization.text("Done")))
                }.ownerVoiceAction(prominent: true).accessibilityIdentifier("ownerVoice.stop")
            } else {
                Button(AppLocalization.text("Stop")) { self.model.finishRecording() }
                    .accessibilityIdentifier("ownerVoice.stop")
            }
            Button(AppLocalization.text("Cancel")) { self.model.cancel() }
                .accessibilityIdentifier("ownerVoice.cancel")
        } else if self.model.isBusy {
            Button(AppLocalization.text("Cancel")) { self.model.cancel() }
                .accessibilityIdentifier("ownerVoice.cancel")
        } else {
            Button(AppLocalization.text(self.model.phase == .ready || self.model.hasProfile ? "Record again" : "Set up my voice")) {
                self.model.start(microphone: self.microphone)
            }.accessibilityIdentifier("ownerVoice.start")
            if self.model.phase == .ready {
                Button { self.model.save() } label: {
                    self.prominent(Text(AppLocalization.text("Save")))
                }.ownerVoiceAction(prominent: true).accessibilityIdentifier("ownerVoice.save")
                Button(AppLocalization.text("Cancel")) { self.model.discardDraft() }
                    .accessibilityIdentifier("ownerVoice.cancel")
            }
            if self.model.hasProfile {
                Button(AppLocalization.text("Delete voice profile"), role: .destructive) { self.model.showDeleteConfirmation = true }
                    .accessibilityIdentifier("ownerVoice.delete")
                    .confirmationDialog(AppLocalization.text("Delete your voice profile?"), isPresented: self.$model.showDeleteConfirmation, titleVisibility: .visible) {
                        Button(AppLocalization.text("Delete"), role: .destructive) { self.model.delete() }
                        Button(AppLocalization.text("Cancel"), role: .cancel) {}
                    } message: {
                        Text(AppLocalization.text("Future meetings will use participant labels until you set up your voice again. Existing transcripts are unchanged."))
                    }
            }
        }
    }
}

private extension View {
    /// The Mac draws these buttons like every other one in its settings; the phone keeps the system's.
    @ViewBuilder func ownerVoiceAction(prominent: Bool = false) -> some View {
        #if os(macOS)
        self.fluidAction(prominent ? .primary : .secondary)
        #else
        if prominent { self.buttonStyle(.borderedProminent) } else { self.buttonStyle(.bordered) }
        #endif
    }
}

@MainActor
final class MeetingOwnerVoiceEnrollmentModel: ObservableObject, PrivateProfileTransitionParticipant {
    enum Phase: Equatable { case idle, preparing, recording, checking, ready, saving }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var hasProfile = false
    @Published private(set) var seconds: Double = 0
    @Published private(set) var level: Float = 0
    @Published private(set) var error: String?
    @Published var showDeleteConfirmation = false
    private let profile = PrivateProfileStorage.current
    private var captureStopID: UUID?
    private var isProfileVisible: Bool { PrivateProfileStorage.isReadable(profile) && PrivateProfileStorage.acceptsNewWork }
    private let audioArbiter: any MeetingAudioActivityArbitrating
    private let service: MeetingOwnerVoiceProfileService
    private let modelResidency: MeetingModelResidencyCoordinator
    private let makeCapture: @MainActor () throws -> MeetingOwnerVoiceEnrollmentCapture
    private var draft: MeetingOwnerVoiceProfileDraft?
    private var operation: Task<Void, Never>?
    private var stopRequested = false
    /// Finishing a recording is the decision to keep it, so a checked sample is saved at once.
    /// A profile boundary that stops the capture clears this and never saves.
    private var savesWhenChecked = true
    var isBusy: Bool { self.phase != .idle && self.phase != .ready }

    init(audioArbiter: any MeetingAudioActivityArbitrating, service: MeetingOwnerVoiceProfileService = .shared,
         modelResidency: MeetingModelResidencyCoordinator = .shared,
         makeCapture: @escaping @MainActor () throws -> MeetingOwnerVoiceEnrollmentCapture = { try MeetingOwnerVoiceEnrollmentCapture() }) {
        self.audioArbiter = audioArbiter
        self.service = service
        self.modelResidency = modelResidency
        // The factory keeps lease/cancellation regressions from opening audio hardware.
        // Production still constructs the existing capture only after model admission.
        self.makeCapture = makeCapture
        PrivateProfileService.shared.register(self)
    }

    func refresh() async {
        guard isProfileVisible else { return }
        do {
            let exists = try await self.service.metadata() != nil
            if isProfileVisible { self.hasProfile = exists }
        } catch { if isProfileVisible { self.error = Self.message(for: error) } }
    }

    func start(microphone: MeetingMicrophoneIdentity?) {
        guard self.isProfileVisible, self.operation == nil,
              !PrivateProfileService.shared.hasRetainedCaptureStopHandler else { return }
        let captureID = UUID()
        guard PrivateProfileService.shared.installCaptureStopHandler(id: captureID, stop: {
            self.savesWhenChecked = false
            self.finishRecording()
            await self.operation?.value
        }) else { return }
        self.captureStopID = captureID
        let preferredMicrophoneUID = SettingsStore.shared.meetingRecordingDefaults.microphoneCoreAudioUID
        self.error = nil; self.draft = nil; self.seconds = 0; self.stopRequested = false; self.savesWhenChecked = true
        self.phase = .preparing
        #if os(macOS)
        MicrophoneUse.shared.follow(self)
        #endif
        self.operation = Task {
            var lease: MeetingAudioActivityLease?
            var modelOperation: UUID?
            var capture: MeetingOwnerVoiceEnrollmentCapture?
            do {
                let acquired = try await self.audioArbiter.acquireMeetingCapture()
                lease = acquired
                try Task.checkCancellation()
                // The audio lease also serves meetings, whose prepared resources are
                // adopted later. Enrollment cannot adopt them. Join an existing idle
                // prime and hold ordinary admission so a queued prime cannot restart.
                modelOperation = try await self.modelResidency.beginOperationRetiringIdle(
                    owner: "voice-enrollment", modelID: "voice-matching")
                try Task.checkCancellation()
                let selected: MeetingMicrophoneIdentity
                if let microphone { selected = microphone }
                else {
                    #if os(iOS)
                    selected = try await IOSMeetingCaptureEngine.defaultMicrophone(preferredUID: preferredMicrophoneUID)
                    #else
                    selected = try await MeetingCaptureSourceCatalog.defaultMicrophone(preferredCoreAudioUID: preferredMicrophoneUID)
                    #endif
                }
                try Task.checkCancellation()
                guard !self.stopRequested else { throw CancellationError() }
                let active = try self.makeCapture()
                capture = active
                try await active.start(microphone: selected)
                if self.isProfileVisible { self.phase = .recording }
                let deadline = ContinuousClock.now.advanced(by: .seconds(25))
                while !self.stopRequested, active.capturedSeconds < MeetingOwnerVoiceEnrollmentCapture.maximumSeconds, ContinuousClock.now < deadline {
                    try active.checkFailure()
                    let captured = active.capturedSeconds
                    if self.isProfileVisible {
                        self.level = captured > self.seconds ? active.recentLevel : self.level / 2
                        self.seconds = captured
                    } else { self.level = 0 }
                    try await Task.sleep(for: .milliseconds(100))
                }
                self.level = 0
                if self.isProfileVisible { self.seconds = active.capturedSeconds; self.phase = .checking }
                var pcm = try await active.stop(discard: false)
                capture = nil
                do {
                    try Task.checkCancellation()
                    self.draft = try await self.service.prepare(samples: pcm, sampleRate: 16_000)
                    pcm = []
                    try Task.checkCancellation()
                } catch { pcm = []; throw error }
                if self.savesWhenChecked, self.isProfileVisible, let draft = self.draft {
                    self.phase = .saving
                    _ = try await self.service.save(draft)
                    if self.isProfileVisible { self.hasProfile = true }
                    self.draft = nil
                }
            } catch {
                if let capture { _ = try? await capture.stop(discard: true) }
                self.draft = nil
                if self.isProfileVisible, !(error is CancellationError) { self.error = Self.message(for: error) }
            }
            if let modelOperation { self.modelResidency.endOperation(modelOperation) }
            if let lease { await self.audioArbiter.release(lease) }
            if Task.isCancelled || !self.isProfileVisible { self.draft = nil; self.error = nil }
            self.level = 0
            self.phase = self.draft == nil ? .idle : .ready
            self.operation = nil
            if self.captureStopID == captureID { self.captureStopID = nil }
            PrivateProfileService.shared.clearCaptureStopHandler(id: captureID)
        }
    }

    func finishRecording() { self.stopRequested = true }

    /// The operation owns its cleanup and keeps itself alive until microphone,
    /// PCM conversion and embedding are joined, then releases the audio lease.
    func cancelIfVisible() { if isProfileVisible { cancel() } }

    func cancel() {
        self.operation?.cancel()
        if self.operation == nil { self.discardDraft() }
    }

    func prepareForPrivateProfileTransition() async throws {
        self.level = 0
        // Busy logout hides the retained owner; only the root Stop action or the
        // existing capture deadline ends enrollment. It never auto-saves a profile.
        if captureStopID != nil { hasProfile = false; return }
        let task = operation; task?.cancel()
        await task?.value
        operation = nil; discardDraft(); hasProfile = false; seconds = 0
    }

    func discardDraft() { self.draft = nil; self.phase = .idle; self.error = nil }

    func save() {
        guard self.isProfileVisible, self.operation == nil, let draft = self.draft else { return }
        self.phase = .saving
        self.operation = Task {
            do {
                _ = try await self.service.save(draft)
                if self.isProfileVisible { self.hasProfile = true }
                self.draft = nil
            } catch { if self.isProfileVisible, !(error is CancellationError) { self.error = Self.message(for: error) } }
            self.phase = self.draft == nil ? .idle : .ready
            self.operation = nil
        }
    }

    func delete() {
        guard self.isProfileVisible, self.operation == nil else { return }
        self.phase = .saving
        self.operation = Task {
            do {
                try await self.service.delete()
                // Discard any idle weights and captured enrollment snapshot. A recording
                // that already claimed its own frozen evidence keeps that separate lease.
                await self.modelResidency.retireIdlePreparation()
                self.hasProfile = false
                self.draft = nil
            } catch { if self.isProfileVisible, !(error is CancellationError) { self.error = Self.message(for: error) } }
            self.phase = .idle
            self.operation = nil
        }
    }

    static func message(for error: Error) -> String {
        if let error = error as? MeetingOwnerVoiceProfileError {
            switch error {
            case .invalidAudio:
                return AppLocalization.text("The voice sample could not be read. Please record it again.")
            case .insufficientSpeech:
                return AppLocalization.text("Not enough clear speech. Read the text aloud for 15 to 20 seconds, then try again.")
            case .inconsistentVoice:
                return AppLocalization.text("The sample contains different voices or too much noise. Record your voice alone in a quiet room.")
            case .invalidProfile:
                return AppLocalization.text("The saved voice profile could not be read. Please set up your voice again.")
            case .staleDraft:
                return AppLocalization.text("The voice profile changed while this sample was being checked. Please record it again.")
            case .busy:
                return AppLocalization.text("Voice setup is already in progress. Wait for it to finish.")
            }
        }
        if error is ASRActivityError || error is MeetingCoordinatorError {
            return AppLocalization.text("Finish the current recording or transcription before setting up your voice.")
        }
        if let error = error as? MeetingCaptureError {
            switch error {
            case .microphonePermissionDenied:
                return AppLocalization.text("Allow microphone access in system Settings, then try again.")
            case .microphoneUnavailable:
                return AppLocalization.text("The selected microphone is unavailable. Choose an available microphone, then try again.")
            default: break
            }
        }
        // A call or another app took the microphone: checking it would not help.
        if let error = error as? MeetingOwnerVoiceCaptureError { return error.localizedDescription }
        return AppLocalization.text("Voice setup could not finish. Check your microphone and connection, then try again.")
    }
}
