import AppKit
import AVFoundation
import Combine
import SwiftUI

/// Presentation only: preserve the user's selected model and the language catalog's order.
enum OnboardingModelRecommendation {
    static func defaultRoutes(forLanguageID languageID: String, from availableRoutes: [VoiceEngineLanguageRoute], memoryBytes: UInt64) -> [VoiceEngineLanguageRoute] {
        guard let first = availableRoutes.first else { return [] }
        if let model = DashboardModelRecommendationPolicy.speechModel(
            memoryBytes: memoryBytes, language: languageID, available: availableRoutes.map(\.model)
        ), let route = availableRoutes.first(where: { $0.model == model }) {
            return [route]
        }
        guard languageID == "en" else { return [first] }
        // Keep the established fallbacks when the current model is unavailable.
        var routes = [first]
        if let builtIn = availableRoutes.first(where: { $0.model == .appleSpeech || $0.model == .appleSpeechAnalyzer }),
           builtIn.id != first.id
        {
            routes.append(builtIn)
        }
        return routes
    }

    /// The language and route onboarding opens with; a nil route keeps the featured recommendation.
    static func initialSelection(
        storedLanguageID: String,
        storedRoutes: [VoiceEngineLanguageRoute],
        defaultRoutes: [VoiceEngineLanguageRoute],
        allRoutes: [VoiceEngineLanguageRoute],
        isSelected: (VoiceEngineLanguageRoute) -> Bool
    ) -> (languageID: String, routeID: String?)? {
        if let route = storedRoutes.first(where: isSelected) {
            return (route.language.id, route.id)
        }
        if !storedRoutes.isEmpty {
            // No saved model fits this language, so the featured recommendation stays the choice.
            return (storedLanguageID, nil)
        }
        // Pichi: among routes that fit the saved model, the distribution's default language comes first.
        if let route = (defaultRoutes + allRoutes).first(where: isSelected) {
            return (route.language.id, route.id)
        }
        // Pichi: otherwise the distribution's default language opens with its featured recommendation.
        guard let route = defaultRoutes.first else { return nil }
        return (route.language.id, nil)
    }
}

struct WelcomeView: View {
    @EnvironmentObject var appServices: AppServices
    @ObservedObject var meetingHistory: MeetingHistorySnapshot
    @Binding var selectedSidebarItem: SidebarItem?
    @Binding var requestedMeetingRoute: MeetingRoute?
    let accessibilityEnabled: Bool
    let openAccessibilitySettings: () -> Void
    let openFluidIntelligenceDemo: () -> Void
    let openShortcutSettings: () -> Void

    var body: some View {
        DashboardView(
            asr: self.appServices.asr,
            meetingHistory: self.meetingHistory,
            selectedSidebarItem: self.$selectedSidebarItem,
            requestedMeetingRoute: self.$requestedMeetingRoute,
            accessibilityEnabled: self.accessibilityEnabled,
            openAccessibilitySettings: self.openAccessibilitySettings,
            openFluidIntelligenceDemo: self.openFluidIntelligenceDemo,
            openShortcutSettings: self.openShortcutSettings
        )
        .task {
            await AudioStartupGate.shared.scheduleOpenAfterInitialUISettled()
            await AudioStartupGate.shared.waitUntilOpen()
            guard !Task.isCancelled else { return }
            self.appServices.asr.micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
            await self.appServices.asr.checkIfModelsExistAsync()
        }
    }
}

struct OnboardingFlowView: View {
    @EnvironmentObject var appServices: AppServices
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.locale) private var locale
    private var asr: ASRService {
        self.appServices.asr
    }

    @ObservedObject private var settings = SettingsStore.shared
    @ObservedObject private var accountSession = AppServices.shared.accountSession
    @ObservedObject private var installations = SpeechModelInstallationSnapshot.shared
    @StateObject private var aiSetup = OnboardingAISetupController.live
    @State private var recommendationMemoryBytes: UInt64 = 0
    @StateObject private var ownerVoice = MeetingOwnerVoiceEnrollmentModel(audioArbiter: AppServices.shared.meetingAudioActivityArbiter)

    @Binding var currentStep: Int
    let accessibilityEnabled: Bool
    let accessibilitySetupInProgress: Bool
    let markAISkipped: () -> Void
    let finishOnboarding: () -> Void
    let finishOnboardingAtGettingStarted: () -> Void
    let openAccessibilitySettings: () -> Void
    let restartApp: () -> Void
    let menuBarManager: MenuBarManager
    @Binding var activeShortcutRecordingTarget: ShortcutRecordingTarget?
    @Binding var shortcutRecordingMessage: String?
    let theme: AppTheme

    @State private var selectedLanguageID = SettingsStore.shared.onboardingSelectedLanguageID
    @State private var selectedModelRouteID: String?
    @State private var hoveredLanguageID: String?
    @State private var hoveredModelRouteID: String?
    @State private var hoveredModelInfoRouteID: String?
    @State private var hoveredModelActionButtonID: String?
    @State private var hoveredPermissionButtonID: String?
    @State private var onboardingInputDevices: [AudioDevice.Device] = []
    @State private var selectedOnboardingInputUID = ""
    @State private var previewedOnboardingInputUID: String?
    @State private var onboardingMicrophoneLevel: CGFloat = 0
    @State private var lastOnboardingMicrophoneLevelUpdate: TimeInterval = 0
    @State private var microphonePreviewTask: Task<Void, Never>?
    @State private var ownerVoiceStartTask: Task<Void, Never>?
    @State private var ownerVoiceSpeechRestoreTask: Task<Void, Never>?
    @State private var ownerVoiceSpeechModelToRestore: SettingsStore.SpeechModel?
    @State private var ownerVoiceProfile = PrivateProfileStorage.current
    @State private var microphonePreviewGeneration: UInt64 = 0
    @State private var onboardingMicrophoneRefreshGeneration: UInt64 = 0
    @State private var isOnboardingFlowVisible = false
    @State private var hoveredFooterButton: OnboardingFooterButton?
    @State private var isShowingAllLanguages = false
    @State private var otherModelsPage = 0
    @State private var isShowingOtherModelRoutes = false
    @State private var preparingModelRouteID: String?
    @State private var isImportingModel = false
    @State private var isCancellingModelImport = false
    @State private var uninstallingModelRouteID: String?
    @State private var modelPreparationTask: Task<Void, Never>?
    @State private var languageSearchText = ""
    @FocusState private var isLanguageSearchFocused: Bool
    @State private var hasPlayedLandingWelcomeSound = false
    @State private var isAccountActionInProgress = false
    @State private var isLeavingAccountAsGuest = false
    @State private var landingGlowCenter = UnitPoint(x: 0.5, y: 0.18)
    @State private var lastLandingGlowLocation = CGPoint(x: -1000, y: -1000)
    private let landingGlowMovementThreshold: CGFloat = 24

    private enum OnboardingFooterButton {
        case back
        case skip
        case next
    }

    private enum OnboardingPillButtonTone {
        case primary
        case secondary
        case destructive
        case update
    }

    private struct OnboardingPillButtonConfiguration {
        let title: String
        let systemImage: String?
        let tone: OnboardingPillButtonTone
        let width: CGFloat?
        let height: CGFloat
        let fontSize: CGFloat
        let iconSize: CGFloat
        let isHovered: Bool
        let isEnabled: Bool
        /// Treat `width` as a minimum and pad the title, so a longer translation widens the pill.
        var growsWithTitle = false
    }

    private enum Step: Int, CaseIterable {
        case landing = 0
        case language = 1
        case voiceModel = 2
        case permissions = 3
        case playground = 4
        case aiEnhancement = 5
        case meetingLocation = 6
        case account = 7
        case ownerVoice = 8

        var analyticsStep: AnalyticsOnboardingStep {
            switch self {
            case .landing: .welcome
            case .language: .language
            case .voiceModel: .voiceModel
            case .permissions: .permissions
            case .ownerVoice: .ownerVoice
            case .playground: .playground
            case .aiEnhancement: .aiEnhancement
            case .meetingLocation: .meetingLocation
            case .account: .account
            }
        }

        var title: String {
            switch self {
            case .landing:
                return "Welcome"
            case .language:
                return "Choose Language"
            case .voiceModel:
                return "Choose Voice Engine"
            case .permissions:
                return "Enable Access"
            case .ownerVoice:
                return "My voice"
            case .aiEnhancement:
                return "Set Up AI Enhancement"
            case .playground:
                return AppBrand.text("Try FluidVoice")
            case .meetingLocation:
                return "Meeting location"
            case .account:
                return AppLocalization.text("account.onboarding.title", defaultValue: "Optional account")
            }
        }

        var subtitle: String {
            switch self {
            case .landing:
                return AppBrand.text("Talk anywhere. FluidVoice types for you.")
            case .language:
                return "Pick the language you speak most."
            case .voiceModel:
                return "Choose the best local engine for your language."
            case .permissions:
                return AppBrand.text("Allow FluidVoice to listen and type into other apps.")
            case .ownerVoice:
                return "Set up your voice so matching speech is labelled You in future recordings. The voice profile stays on this device."
            case .aiEnhancement:
                return "Optional: Configure AI post-processing or skip this step."
            case .playground:
                return "Use your dictation shortcut once before finishing setup."
            case .meetingLocation:
                return "Optional: Add the meeting address using your location."
            case .account:
                return AppLocalization.text("account.guest.explanation", defaultValue: "Sign-in is optional. You can record and export without an account.")
            }
        }
    }

    private var step: Step {
        Step(rawValue: DesktopOnboardingNavigation.resolvedStep(self.currentStep, includesAccount: self.includesAccountStep)) ?? .voiceModel
    }

    private var includesAccountStep: Bool {
        self.accountSession.configuration != nil
    }

    private var isAccountBusy: Bool {
        self.isAccountActionInProgress || self.isLeavingAccountAsGuest || self.accountSession.state == .signingIn
    }

    private var isOwnerVoiceBusy: Bool {
        self.ownerVoiceStartTask != nil || self.ownerVoiceSpeechRestoreTask != nil || self.ownerVoice.isBusy
    }

    private var progressValue: Double {
        DesktopOnboardingNavigation.progress(at: self.step.rawValue, includesAccount: self.includesAccountStep, includesCurrent: false)
    }

    private var compactProgressValue: Double {
        DesktopOnboardingNavigation.progress(at: self.step.rawValue, includesAccount: self.includesAccountStep, includesCurrent: true)
    }

    private var popularOnboardingLanguages: [VoiceEngineLanguage] {
        VoiceEngineLanguageCatalog.popularLanguages()
    }

    private var selectedOnboardingLanguage: VoiceEngineLanguage? {
        VoiceEngineLanguageCatalog.language(id: self.selectedLanguageID)
            ?? VoiceEngineLanguageCatalog.defaultOnboardingLanguage()
    }

    private var searchedOnboardingLanguages: [VoiceEngineLanguage] {
        VoiceEngineLanguageCatalog.searchableLanguages(query: self.languageSearchText, locale: self.locale)
    }

    private var selectedLanguageRoutes: [VoiceEngineLanguageRoute] {
        guard let language = self.selectedOnboardingLanguage else { return [] }
        return VoiceEngineLanguageCatalog.routes(for: language)
    }

    private var selectedOnboardingRoute: VoiceEngineLanguageRoute? {
        if let selectedModelRouteID,
           let selectedRoute = self.selectedLanguageRoutes.first(where: { $0.id == selectedModelRouteID })
        {
            return selectedRoute
        }

        // A saved model is adopted once, by syncOnboardingSelectionFromSettings. Otherwise, until the user taps a card,
        // the choice is the featured recommendation; a model this flow applied for an earlier language is not a choice.
        return self.defaultDisplayedModelRoutes.first
    }

    private var defaultDisplayedModelRoutes: [VoiceEngineLanguageRoute] {
        OnboardingModelRecommendation.defaultRoutes(
            forLanguageID: self.selectedOnboardingLanguage?.id ?? self.selectedLanguageID,
            from: self.selectedLanguageRoutes,
            memoryBytes: self.recommendationMemoryBytes
        )
    }

    private var otherModelRoutes: [VoiceEngineLanguageRoute] {
        let defaultRouteIDs = Set(self.defaultDisplayedModelRoutes.map(\.id))
        return self.selectedLanguageRoutes.filter { !defaultRouteIDs.contains($0.id) }
    }

    private var recommendedOnboardingModel: SettingsStore.SpeechModel {
        self.selectedOnboardingRoute?.model ?? SettingsStore.SpeechModel.defaultModel
    }

    private var recommendedModelReasonText: String {
        guard let language = self.selectedOnboardingLanguage else {
            return AppLocalization.text("Choose a language", locale: self.locale)
        }
        return AppLocalization.format("Recommended for %@. You can see more options if needed.", language.localizedDisplayName(locale: self.locale))
    }

    private var isRecommendedModelDownloaded: Bool {
        self.isOnboardingModelDownloaded(self.recommendedOnboardingModel)
    }

    private var isPreparingRecommendedModel: Bool {
        self.isPreparingOnboardingModel(self.recommendedOnboardingModel)
    }

    private var isRecommendedModelReady: Bool {
        self.isOnboardingModelReady(self.recommendedOnboardingModel)
    }

    private var isVoiceModelReady: Bool {
        guard let route = self.selectedOnboardingRoute else {
            return false
        }
        return self.isOnboardingRouteReady(route)
    }

    private var isModelPreparationInProgress: Bool {
        guard self.step == .voiceModel else {
            return false
        }
        return self.preparingModelRouteID != nil
            || self.asr.hasActiveModelPreparation
            || self.asr.hasActiveModelDownload
            || self.asr.isCancellingModelPreparation
            || self.asr.isDownloadingModel
            || (self.asr.isLoadingModel && !self.asr.isAsrReady)
    }

    private var isMicrophoneReady: Bool {
        self.asr.micStatus == .authorized
    }

    private var isAccessibilityReady: Bool {
        self.accessibilityEnabled
    }

    private var isPermissionsReady: Bool {
        self.isMicrophoneReady && self.isAccessibilityReady
    }

    private var isAIReady: Bool {
        self.settings.onboardingAISkipped || DictationAIPostProcessingGate.isOnboardingChoiceConfigured()
    }

    private var isPlaygroundReady: Bool {
        self.settings.onboardingPlaygroundValidated || self.settings.onboardingPlaygroundSkipped
    }

    private var onboardingShortcuts: [String] {
        self.settings.primaryDictationShortcuts.map(\.displayString)
    }

    private var isRecordingAnyShortcut: Bool {
        self.activeShortcutRecordingTarget != nil
    }

    private var isRecordingPrimaryShortcut: Bool {
        self.activeShortcutRecordingTarget?.isPrimaryDictation == true
    }

    private var canContinue: Bool {
        guard !self.isModelPreparationInProgress else {
            return false
        }

        switch self.step {
        case .landing:
            return true
        case .language:
            return !self.selectedLanguageRoutes.isEmpty
        case .voiceModel:
            return self.isVoiceModelReady
        case .permissions:
            return self.isPermissionsReady
        case .ownerVoice:
            return !self.isOwnerVoiceBusy && self.ownerVoice.hasProfile
        case .aiEnhancement:
            return self.isAIReady
        case .playground:
            return self.isPlaygroundReady && !self.asr.isRunning && !self.isRecordingAnyShortcut
        case .meetingLocation:
            return true
        case .account:
            return !self.isAccountBusy
        }
    }

    private var primaryButtonTitle: String {
        switch self.step {
        case .landing:
            return "Next"
        case .language:
            return "Continue"
        case .meetingLocation:
            return self.includesAccountStep ? "Continue" : "Finish Setup"
        case .account:
            return self.accountSession.state == .signedIn ? AppLocalization.text("Finish Setup")
                : AppLocalization.text("account.action.guest", defaultValue: "Continue as guest")
        default:
            return "Continue"
        }
    }

    var body: some View {
        // One still backdrop, light and progress for every step; only step content moves.
        ZStack {
            FluidOnboardingLandingBackdrop(glowCenter: self.landingGlowCenter, breathes: self.step == .landing)
            FluidOnboardingLandingHoverTracker(
                onMove: { location, size in self.updateLandingGlow(location: location, in: size) },
                onExit: { self.resetLandingGlow() }
            )
            .accessibilityHidden(true)

            ZStack {
                self.stepContent
                    .id(self.step)
                    .transition(self.reduceMotion ? .opacity : FluidOnboardingMotion.stepTransition)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)

            if self.step != .landing {
                FluidOnboardingCompactProgress(value: self.compactProgressValue)
                    .padding(.top, FluidOnboardingLayout.progressTopInset)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .transition(.opacity)
            }
        }
        .animation(self.reduceMotion ? FluidOnboardingMotion.crossfade : FluidOnboardingMotion.step, value: self.currentStep)
        .background {
            FluidOnboardingWindowTransparency()
        }
        .task {
            let hardware = await PrivateAIMacHardware.current()
            guard !Task.isCancelled else { return }
            self.recommendationMemoryBytes = hardware.memoryBytes
        }
        .onAppear {
            self.installations.refresh()
            Task {
                let catalog = CompactSpeechModelReleaseCatalog.shared
                let revision = catalog.revision
                await catalog.refreshIfNeeded()
                if catalog.revision != revision { self.installations.refresh() }
            }
            self.isOnboardingFlowVisible = true
            self.syncOnboardingSelectionFromSettings()
            self.playLandingWelcomeSoundIfNeeded()
            self.refreshOnboardingMicrophoneAuthorization(checkModels: true)
            let origin = self.settings.analyticsOnboardingOrigin
            AnalyticsService.shared.recordOnboardingStarted(origin: origin)
            AnalyticsService.shared.recordOnboardingStepViewed(self.step.analyticsStep, origin: origin)
        }
        .onChange(of: self.currentStep) { _, _ in
            if self.step != .ownerVoice {
                self.ownerVoiceStartTask?.cancel()
                self.ownerVoiceSpeechRestoreTask?.cancel()
                self.ownerVoiceSpeechModelToRestore = nil
                self.ownerVoice.cancelIfVisible()
            }
            if self.step != .voiceModel {
                self.cancelOnboardingModelPreparation()
            }
            if self.step == .permissions, self.isMicrophoneReady {
                self.refreshOnboardingMicrophones(startPreview: true)
            } else {
                self.stopOnboardingMicrophonePreview()
            }
            self.playLandingWelcomeSoundIfNeeded()
            AnalyticsService.shared.recordOnboardingStepViewed(
                self.step.analyticsStep,
                origin: self.settings.analyticsOnboardingOrigin
            )
        }
        .onChange(of: self.ownerVoice.phase) { _, _ in
            if !self.ownerVoice.isBusy { self.restoreSpeechAfterOwnerVoiceIfNeeded() }
        }
        .onReceive(NotificationCenter.default.publisher(for: PrivateProfileService.willConceal)) { _ in
            self.cancelOwnerVoiceWorkForConceal()
        }
        .onChange(of: self.isMicrophoneReady) { _, isReady in
            guard self.step == .permissions else { return }
            if isReady {
                self.refreshOnboardingMicrophones(startPreview: true)
            } else {
                self.stopOnboardingMicrophonePreview()
            }
        }
        .onChange(of: self.asr.isStarting) { _, isStarting in
            guard self.isOnboardingFlowVisible,
                  self.step == .permissions,
                  self.isMicrophoneReady
            else { return }
            if isStarting {
                self.suspendOnboardingMicrophonePreviewForDictation()
            }
        }
        .onReceive(self.asr.audioCaptureStateDidSettle) {
            guard self.isOnboardingFlowVisible,
                  self.step == .permissions,
                  self.isMicrophoneReady
            else { return }
            if self.asr.isRunning || self.asr.isStarting {
                self.suspendOnboardingMicrophonePreviewForDictation()
            } else {
                self.refreshOnboardingMicrophones(startPreview: true)
            }
        }
        .onDisappear {
            self.ownerVoiceStartTask?.cancel()
            self.ownerVoiceSpeechRestoreTask?.cancel()
            self.ownerVoiceSpeechModelToRestore = nil
            self.ownerVoice.cancelIfVisible()
            self.isOnboardingFlowVisible = false
            self.onboardingMicrophoneRefreshGeneration &+= 1
            self.cancelOnboardingModelPreparation()
            self.stopOnboardingMicrophonePreview()
        }
        .onReceive(self.asr.audioLevelPublisher) { level in
            guard self.step == .permissions,
                  self.isMicrophoneReady,
                  self.asr.isMicrophonePreviewActive,
                  self.asr.isRunning == false,
                  self.asr.isStarting == false
            else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard level == 0 || now - self.lastOnboardingMicrophoneLevelUpdate >= 0.05 else {
                return
            }
            self.lastOnboardingMicrophoneLevelUpdate = now
            self.onboardingMicrophoneLevel = level
        }
        .onChange(of: self.appServices.audioObserver.changeTick) { _, _ in
            guard self.step == .permissions, self.isMicrophoneReady else { return }
            self.refreshOnboardingMicrophones(startPreview: true)
        }
        .onChange(of: self.appServices.audioObserver.inputAvailabilityTick) { _, _ in
            guard self.step == .permissions, self.isMicrophoneReady else { return }
            self.refreshOnboardingMicrophones(startPreview: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            self.syncOnboardingSelectionFromSettings()
            self.refreshOnboardingMicrophoneAuthorization()
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(AppBrand.text("Welcome to FluidVoice"))
                .font(self.theme.typography.title)
                .foregroundStyle(self.theme.palette.primaryText)

            Text(AppLocalization.text(self.step.subtitle))
                .font(self.theme.typography.bodySmall)
                .foregroundStyle(self.theme.palette.secondaryText)

            HStack {
                Text(AppLocalization.format("Step %lld of %lld",
                    DesktopOnboardingNavigation.stepNumber(at: self.step.rawValue, includesAccount: self.includesAccountStep),
                    DesktopOnboardingNavigation.orderedSteps(includesAccount: self.includesAccountStep).count))
                    .font(self.theme.typography.captionStrong)
                    .foregroundStyle(self.theme.palette.secondaryText)
                Spacer()
                Text(AppLocalization.text(self.step.title))
                    .font(self.theme.typography.captionStrong)
                    .foregroundStyle(self.theme.palette.accentText)
            }

            ProgressView(value: self.progressValue)
                .tint(self.theme.palette.accent)
        }
        .padding(24)
    }

    @ViewBuilder
    private var stepContent: some View {
        switch self.step {
        case .landing:
            self.landingStep
        case .language:
            self.languageStep
        case .voiceModel:
            self.voiceModelStep
        case .permissions:
            self.permissionsStep
        case .ownerVoice:
            self.ownerVoiceStep
        case .aiEnhancement:
            self.aiEnhancementStep
        case .playground:
            self.playgroundStep
        case .meetingLocation:
            self.meetingLocationStep
        case .account:
            self.accountStep
        }
    }

    private var landingStep: some View {
        GeometryReader { proxy in
            let landing = self.theme.metrics.onboardingSurface.landing

            ZStack {
                VStack(spacing: 0) {
                    OnboardingFittedContent(width: landing.contentWidth + 48) {
                        FluidOnboardingLandingHero(
                            eyebrow: AppBrand.appName,
                            title: "Just speak.",
                            accentTitle: "We'll handle the rest.",
                            firstDetail: AppBrand.tagline,
                            secondDetail: "Built for creators, thinkers, and builders."
                        ) { EmptyView() }
                            .padding(24)
                    }
                    HStack {
                        Spacer()
                        FluidOnboardingLandingPrimaryButton(title: "Next", action: self.forThisStep { self.goNext() })
                            .frame(
                                width: FluidOnboardingLandingPrimaryButton.size.width,
                                height: FluidOnboardingLandingPrimaryButton.size.height
                            )
                    }
                    .padding(.horizontal, FluidOnboardingLayout.footerHorizontalInset)
                    .padding(.bottom, FluidOnboardingLayout.footerBottomInset)
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
            }
        }
    }

    private func updateLandingGlow(location: CGPoint, in size: CGSize) {
        guard !self.reduceMotion else { return }
        guard location.x.isFinite, location.y.isFinite, size.width > 0, size.height > 0 else { return }

        let dx = location.x - self.lastLandingGlowLocation.x
        let dy = location.y - self.lastLandingGlowLocation.y
        guard (dx * dx) + (dy * dy) > (self.landingGlowMovementThreshold * self.landingGlowMovementThreshold) else { return }

        self.lastLandingGlowLocation = location
        let normalizedX = min(max(location.x / size.width, 0), 1)
        let normalizedY = min(max(location.y / size.height, 0), 1)

        withAnimation(.easeOut(duration: 0.22)) {
            self.landingGlowCenter = UnitPoint(x: normalizedX, y: normalizedY)
        }
    }

    private func resetLandingGlow() {
        guard !self.reduceMotion else { return }
        self.lastLandingGlowLocation = CGPoint(x: -1000, y: -1000)

        withAnimation(.easeOut(duration: 0.35)) {
            self.landingGlowCenter = UnitPoint(x: 0.5, y: 0.18)
        }
    }

    private func playLandingWelcomeSoundIfNeeded() {
        guard self.step == .landing, !self.hasPlayedLandingWelcomeSound else { return }
        Task { @MainActor in
            await AudioStartupGate.shared.scheduleOpenAfterInitialUISettled()
            await AudioStartupGate.shared.waitUntilOpen()
            guard self.isOnboardingFlowVisible,
                  self.step == .landing,
                  self.hasPlayedLandingWelcomeSound == false
            else { return }
            self.hasPlayedLandingWelcomeSound = true
            OnboardingSoundPlayer.shared.playWelcomeSound()
        }
    }

    private var languageStep: some View {
        GeometryReader { proxy in
            ZStack {
                VStack(spacing: 0) {
                    Color.clear.frame(height: FluidOnboardingLayout.progressReservedHeight)

                    OnboardingFittedContent(width: 760) {
                        VStack(spacing: 0) {
                            FluidOnboardingCompactAppIconMark()
                                .padding(.bottom, 22)

                            Text("What language will\nyou speak most?")
                                .font(.fluidSystem(size: 28, weight: .semibold, role: .title))
                                .foregroundStyle(self.theme.palette.primaryText)
                                .multilineTextAlignment(.center)
                                .lineSpacing(4)
                                .padding(.bottom, 18)

                            Text("We'll show the best voice engines for it.")
                                .font(.fluidSystem(size: 15, weight: .medium))
                                .foregroundStyle(self.theme.palette.secondaryText)
                                .padding(.bottom, 26)

                            LazyVGrid(
                                columns: [
                                    GridItem(.fixed(200), spacing: 16),
                                    GridItem(.fixed(200), spacing: 16),
                                    GridItem(.fixed(200), spacing: 16),
                                ],
                                spacing: 16
                            ) {
                                ForEach(self.popularOnboardingLanguages) { language in
                                    self.languageChoiceCard(for: language)
                                }

                                self.otherLanguageCard
                            }
                            .frame(width: 632)

                            if self.isShowingAllLanguages {
                                self.allLanguagesPicker
                                    .padding(.top, 18)
                            }

                            Text("You can change this later in Speech & AI.")
                                .font(.fluidSystem(size: 12, weight: .medium))
                                .foregroundStyle(self.theme.palette.secondaryText)
                                .padding(.top, 18)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 30)
                        .padding(.bottom, 12)
                    }

                    self.cinematicFooter(
                        continueTitle: "Continue",
                        canContinue: self.canContinue
                    ) {
                        self.handlePrimaryAction()
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
            }
        }
    }

    private func languageChoiceCard(for language: VoiceEngineLanguage) -> some View {
        let isSelected = self.selectedLanguageID == language.id
        let isHovered = self.hoveredLanguageID == language.id
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        let cardFillOpacity = isSelected
            ? (isHovered ? 0.15 : 0.075)
            : (isHovered ? 0.10 : 0.04)
        let borderColor = isSelected
            ? self.theme.palette.accent.opacity(isHovered ? 1 : 0.92)
            : (isHovered ? self.theme.palette.accent.opacity(0.58) : self.theme.palette.primaryText.opacity(0.10))
        let borderWidth: CGFloat = isSelected
            ? (isHovered ? 1.8 : 1.4)
            : (isHovered ? 1.2 : 1)
        let shadowColor = isSelected
            ? self.theme.palette.accent.opacity(isHovered ? 0.36 : 0.18)
            : self.theme.palette.accent.opacity(isHovered ? 0.18 : 0)
        let shadowRadius: CGFloat = isSelected
            ? (isHovered ? 24 : 18)
            : (isHovered ? 20 : 14)

        return Button {
            self.selectOnboardingLanguage(language)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "globe")
                    .font(.fluidSystem(size: 17, weight: .semibold))
                    .foregroundStyle(isSelected ? self.theme.palette.accentText : self.theme.palette.secondaryText)
                    .frame(width: 22)

                Text(language.localizedDisplayName(locale: self.locale))
                    .font(.fluidSystem(size: 15, weight: .semibold))
                    .foregroundStyle(self.theme.palette.primaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.76)

                Spacer(minLength: 0)

                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.fluidSystem(size: 12, weight: .bold))
                        .foregroundStyle(self.theme.palette.accentText)
                }
            }
            .padding(.horizontal, 15)
            .frame(width: 200, height: 58)
            .background(
                shape
                    .fill(self.theme.palette.primaryText.opacity(cardFillOpacity))
                    .overlay(
                        shape.stroke(
                            borderColor,
                            lineWidth: borderWidth
                        )
                    )
            )
            .shadow(color: shadowColor, radius: shadowRadius, x: 0, y: 0)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { isHovered in
            if isHovered {
                self.setHoveredLanguage(language.id)
            } else if self.hoveredLanguageID == language.id {
                self.setHoveredLanguage(nil)
            }
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    self.selectOnboardingLanguage(language)
                }
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(language.localizedDisplayName(locale: self.locale)))
        .accessibilityValue(Text(LocalizedStringKey(isSelected ? "Selected" : "")))
    }

    private var otherLanguageCard: some View {
        let isSelected = self.selectedOnboardingLanguage?.isPopular == false
        let isHovered = self.hoveredLanguageID == "other"
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        let fillOpacity = isSelected
            ? (isHovered ? 0.15 : 0.075)
            : (isHovered ? 0.10 : 0.04)
        let borderColor = isSelected
            ? self.theme.palette.accent.opacity(isHovered ? 1 : 0.92)
            : (isHovered ? self.theme.palette.accent.opacity(0.58) : self.theme.palette.primaryText.opacity(self.isShowingAllLanguages ? 0.16 : 0.10))
        let shadowColor = isSelected
            ? self.theme.palette.accent.opacity(isHovered ? 0.36 : 0.18)
            : self.theme.palette.accent.opacity(isHovered ? 0.18 : 0)

        return Button {
            self.toggleAllLanguagesPicker()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "ellipsis")
                    .font(.fluidSystem(size: 18, weight: .bold))
                    .foregroundStyle(isSelected ? self.theme.palette.accentText : self.theme.palette.secondaryText)
                    .frame(width: 22)

                Text(isSelected
                    ? (self.selectedOnboardingLanguage?.localizedDisplayName(locale: self.locale) ?? "")
                    : AppLocalization.text("Other", locale: self.locale))
                    .font(.fluidSystem(size: 15, weight: .semibold))
                    .foregroundStyle(self.theme.palette.primaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.70)

                Spacer(minLength: 0)

                Image(systemName: self.isShowingAllLanguages ? "chevron.up" : "chevron.down")
                    .font(.fluidSystem(size: 10, weight: .bold))
                    .foregroundStyle(self.theme.palette.secondaryText)
            }
            .padding(.horizontal, 15)
            .frame(width: 200, height: 58)
            .background(
                shape
                    .fill(self.theme.palette.primaryText.opacity(fillOpacity))
                    .overlay(
                        shape.stroke(
                            borderColor,
                            lineWidth: isSelected ? 1.4 : 1
                        )
                    )
            )
            .shadow(color: shadowColor, radius: isSelected ? (isHovered ? 24 : 18) : 20, x: 0, y: 0)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { isHovered in
            self.setHoveredLanguage(isHovered ? "other" : nil)
        }
        .accessibilityLabel("Other languages")
        .accessibilityValue(Text(LocalizedStringKey(self.isShowingAllLanguages ? "Expanded" : "Collapsed")))
    }

    private var allLanguagesPicker: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.fluidSystem(size: 13, weight: .semibold))
                    .foregroundStyle(self.theme.palette.secondaryText)

                TextField(
                    "",
                    text: self.$languageSearchText,
                    prompt: Text("Search supported languages")
                        .foregroundStyle(self.theme.palette.secondaryText)
                )
                .textFieldStyle(.plain)
                .font(.fluidSystem(size: 14, weight: .medium))
                .foregroundStyle(self.theme.palette.primaryText)
                .focused(self.$isLanguageSearchFocused)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 12)
            .frame(width: 530, height: 38)
            .contentShape(Rectangle())
            .onTapGesture {
                self.isLanguageSearchFocused = true
            }
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(self.theme.palette.primaryText.opacity(0.07))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(self.theme.palette.primaryText.opacity(0.10), lineWidth: 1)
                    )
            )

            Menu("Choose a language") {
                ForEach(self.searchedOnboardingLanguages) { language in
                    Button { self.selectOnboardingLanguage(language) } label: {
                        Text(language.localizedDisplayName(locale: self.locale))
                    }
                }
            }
            .fluidDropdownStyle()
            .frame(width: 632)
        }
    }

    private func languageSearchRow(for language: VoiceEngineLanguage) -> some View {
        let isSelected = self.selectedLanguageID == language.id

        return Button {
            self.selectOnboardingLanguage(language)
        } label: {
            HStack(spacing: 10) {
                Text(language.localizedDisplayName(locale: self.locale))
                    .font(.fluidSystem(size: 13, weight: .semibold))
                    .foregroundStyle(self.theme.palette.primaryText)

                Spacer()

                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.fluidSystem(size: 13, weight: .bold))
                        .foregroundStyle(self.theme.palette.accentText)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? self.theme.palette.elevatedCardBackground : self.theme.palette.cardBackground)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
    }

    private func cinematicFooter(
        continueTitle: String,
        canContinue: Bool,
        continueAction: @escaping () -> Void,
        skipTitle: String? = nil,
        canSkip: Bool = false,
        skipAction: (() -> Void)? = nil
    ) -> some View {
        let canNavigateBack = !self.isModelPreparationInProgress && !self.asr.isRunning && !self.isRecordingAnyShortcut && !self.isAccountBusy && !self.isOwnerVoiceBusy

        return HStack {
            self.cinematicFooterButton(
                title: "Back",
                kind: .back,
                isEnabled: canNavigateBack
            ) {
                self.goBack()
            }
            .keyboardShortcut(.cancelAction)

            Spacer()

            if let skipTitle, let skipAction {
                self.cinematicFooterButton(
                    title: skipTitle,
                    kind: .skip,
                    isEnabled: canSkip
                ) {
                    skipAction()
                }
            }

            self.voiceModelContinueHint

            self.cinematicFooterButton(
                title: continueTitle,
                kind: .next,
                isEnabled: canContinue
            ) {
                continueAction()
            }
            .keyboardShortcut(.defaultAction)
        }
        .padding(.horizontal, FluidOnboardingLayout.footerHorizontalInset)
        .padding(.bottom, FluidOnboardingLayout.footerBottomInset)
    }

    private func cinematicFooterButton(
        title: String,
        kind: OnboardingFooterButton,
        isEnabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let isPrimary = kind == .next
        let isHovered = self.hoveredFooterButton == kind && isEnabled

        return self.onboardingPillButton(
            configuration: OnboardingPillButtonConfiguration(
                title: title,
                systemImage: nil,
                tone: isPrimary ? .primary : .secondary,
                width: FluidOnboardingLayout.footerButtonWidth,
                height: FluidOnboardingLayout.footerButtonHeight,
                fontSize: FluidOnboardingLayout.footerButtonFontSize,
                iconSize: 14,
                isHovered: isHovered,
                isEnabled: isEnabled,
                growsWithTitle: true
            ),
            action: self.forThisStep(action)
        ) { isHovered in
            self.setHoveredFooterButton(isHovered ? kind : nil)
        }
        .accessibilityLabel(Text(LocalizedStringKey(title)))
    }

    private func setHoveredFooterButton(_ button: OnboardingFooterButton?) {
        guard self.hoveredFooterButton != button else { return }
        if self.reduceMotion {
            self.hoveredFooterButton = button
        } else {
            withAnimation(.easeOut(duration: 0.14)) {
                self.hoveredFooterButton = button
            }
        }
    }

    private func setHoveredLanguage(_ languageID: String?) {
        guard self.hoveredLanguageID != languageID else { return }
        if self.reduceMotion {
            self.hoveredLanguageID = languageID
        } else {
            withAnimation(.easeOut(duration: 0.14)) {
                self.hoveredLanguageID = languageID
            }
        }
    }

    private func toggleAllLanguagesPicker() {
        if self.isShowingAllLanguages {
            self.isShowingAllLanguages = false
            self.isLanguageSearchFocused = false
            self.languageSearchText = ""
        } else {
            self.isShowingAllLanguages = true
            self.isLanguageSearchFocused = true
        }
    }

    private func selectOnboardingLanguage(_ language: VoiceEngineLanguage) {
        guard self.selectedLanguageID != language.id else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            self.selectedLanguageID = language.id
            self.settings.onboardingSelectedLanguageID = language.id
            self.selectedModelRouteID = nil
            self.isShowingOtherModelRoutes = false
            self.isLanguageSearchFocused = false
            if language.isPopular {
                self.isShowingAllLanguages = false
                self.languageSearchText = ""
            }
            self.resetTryoutValidationForSetupChange()
        }
    }

    private func syncOnboardingSelectionFromSettings() {
        let allRoutes = VoiceEngineLanguageCatalog.allLanguages()
            .flatMap { VoiceEngineLanguageCatalog.routes(for: $0) }

        let storedLanguageID = self.settings.onboardingSelectedLanguageID
        guard case let (languageID, routeID)? = OnboardingModelRecommendation.initialSelection(
            storedLanguageID: storedLanguageID,
            storedRoutes: VoiceEngineLanguageCatalog.routes(forLanguageID: storedLanguageID),
            defaultRoutes: VoiceEngineLanguageCatalog.defaultOnboardingLanguage()
                .map { VoiceEngineLanguageCatalog.routes(for: $0) } ?? [],
            allRoutes: allRoutes,
            isSelected: { self.isRouteModelAndLanguageSettingsSelected($0) }
        ) else {
            return
        }

        guard self.selectedLanguageID != languageID || self.selectedModelRouteID != routeID else {
            return
        }

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            self.selectedLanguageID = languageID
            self.selectedModelRouteID = routeID
            self.isShowingOtherModelRoutes = false
            self.languageSearchText = ""
            self.isLanguageSearchFocused = false
        }
    }

    private var voiceModelStep: some View {
        GeometryReader { proxy in
            ZStack {
                VStack(spacing: 0) {
                    Color.clear.frame(height: FluidOnboardingLayout.progressReservedHeight)

                    OnboardingFittedContent(width: 760) {
                        VStack(spacing: 0) {
                            FluidOnboardingCompactAppIconMark()
                                .padding(.bottom, 22)

                            Text("Choose your\nvoice engine")
                                .font(.fluidSystem(size: 28, weight: .semibold, role: .title))
                                .foregroundStyle(self.theme.palette.primaryText)
                                .multilineTextAlignment(.center)
                                .lineSpacing(4)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.bottom, 16)

                            Text(self.recommendedModelReasonText)
                                .font(.fluidSystem(size: 15, weight: .medium))
                                .foregroundStyle(self.theme.palette.secondaryText)
                                .multilineTextAlignment(.center)
                                .padding(.bottom, 14)

                            Text(self.selectedOnboardingLanguage?.localizedDisplayName(locale: self.locale) ?? "")
                                .font(.fluidSystem(size: 13, weight: .semibold))
                                .foregroundStyle(self.theme.palette.accentText)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(
                                    Capsule()
                                        .fill(self.theme.palette.elevatedCardBackground)
                                        .overlay(Capsule().stroke(self.theme.palette.accent.opacity(0.24), lineWidth: 1))
                                )
                                .padding(.bottom, 18)

                            VStack(spacing: 10) {
                                let defaultRoutes = self.isShowingOtherModelRoutes ? [] : self.defaultDisplayedModelRoutes
                                if defaultRoutes.count == 1, let route = defaultRoutes.first {
                                    self.onboardingRouteCard(for: route)
                                } else if !defaultRoutes.isEmpty {
                                    HStack(spacing: 16) {
                                        ForEach(defaultRoutes) { route in
                                            self.onboardingRouteCard(for: route)
                                        }
                                    }
                                }

                                if !self.otherModelRoutes.isEmpty {
                                    self.otherModelRoutesToggleButton
                                }

                                if self.isShowingOtherModelRoutes {
                                    LazyVGrid(
                                        columns: [
                                            GridItem(.fixed(292), spacing: 16, alignment: .top),
                                            GridItem(.fixed(292), spacing: 16, alignment: .top),
                                        ],
                                        spacing: 16
                                    ) {
                                        let page = min(self.otherModelsPage, max(0, (self.otherModelRoutes.count - 1) / 2))
                                        ForEach(Array(self.otherModelRoutes.dropFirst(page * 2).prefix(2))) { route in
                                            self.onboardingRouteCard(for: route, enablesHover: false)
                                        }
                                    }
                                    HStack(spacing: 16) {
                                        let lastPage = max(0, (self.otherModelRoutes.count - 1) / 2)
                                        let page = min(self.otherModelsPage, lastPage)
                                        Button("Previous models") { self.otherModelsPage = max(0, page - 1) }
                                            .disabled(page == 0)
                                        Text("\(page + 1) / \(lastPage + 1)")
                                        Button("Next models") { self.otherModelsPage = min(lastPage, page + 1) }
                                            .disabled(page == lastPage)
                                    }
                                    .font(self.theme.typography.caption)
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 2)
                            .transaction { transaction in
                                transaction.animation = nil
                            }
                            .frame(width: 608)

                            if self.isModelPreparationInProgress {
                                Label(AppBrand.text("First-time setup can take a few minutes while your Mac prepares the model. Please keep FluidVoice open."), systemImage: "clock.arrow.circlepath")
                                    .font(self.theme.typography.captionStrong)
                                    .foregroundStyle(self.theme.palette.warning)
                                    .labelStyle(.titleAndIcon)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.86)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(
                                        Capsule()
                                            .fill(self.theme.palette.elevatedCardBackground)
                                            .overlay(Capsule().stroke(self.theme.palette.warning.opacity(0.24), lineWidth: 1))
                                    )
                                    .padding(.top, 14)
                            }

                            Text("You can switch models later in Speech & AI.")
                                .font(.fluidSystem(size: 12, weight: .medium))
                                .foregroundStyle(self.theme.palette.secondaryText)
                                .padding(.top, self.isModelPreparationInProgress ? 8 : 18)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 30)
                        .padding(.bottom, 12)
                    }

                    self.cinematicFooter(
                        continueTitle: "Continue",
                        canContinue: self.canContinue
                    ) {
                        self.handlePrimaryAction()
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
            }
        }
    }

    private var permissionsStep: some View {
        GeometryReader { proxy in
            ZStack {
                VStack(spacing: 0) {
                    Color.clear.frame(height: FluidOnboardingLayout.progressReservedHeight)

                    OnboardingFittedContent(width: 760) {
                        VStack(spacing: 0) {
                            FluidOnboardingCompactAppIconMark()
                                .padding(.bottom, 22)

                            Text(AppBrand.text("Let FluidVoice\nlisten and type"))
                                .font(.fluidSystem(size: 28, weight: .semibold, role: .title))
                                .foregroundStyle(self.theme.palette.primaryText)
                                .multilineTextAlignment(.center)
                                .lineSpacing(4)
                                .padding(.bottom, 16)

                            Text("Two quick permissions make dictation work anywhere.")
                                .font(.fluidSystem(size: 15, weight: .medium))
                                .foregroundStyle(self.theme.palette.secondaryText)
                                .padding(.bottom, 28)

                            VStack(spacing: 14) {
                                self.permissionRow(
                                    stepNumber: 1,
                                    title: self.isMicrophoneReady ? "Microphone access allowed" : "Allow microphone",
                                    subtitle: self.microphonePermissionSubtitle,
                                    systemImage: "mic.fill",
                                    isReady: self.isMicrophoneReady,
                                    actionTitle: self.microphoneActionButtonTitle
                                ) {
                                    self.handleMicrophoneAction()
                                }

                                if self.isMicrophoneReady {
                                    OnboardingMicrophoneSetupPanel(
                                        devices: self.orderedOnboardingInputDevices,
                                        selectedUID: self.selectedOnboardingInputUID,
                                        level: self.onboardingMicrophoneLevel,
                                        errorMessage: self.asr.microphonePreviewError,
                                        onSelect: { self.selectOnboardingMicrophone(uid: $0) }
                                    )
                                    .transition(.opacity.combined(with: .move(edge: .top)))
                                }

                                self.permissionRow(
                                    stepNumber: 2,
                                    title: self.accessibilityPermissionTitle,
                                    subtitle: self.accessibilityPermissionSubtitle,
                                    systemImage: "keyboard.fill",
                                    isReady: self.isAccessibilityReady,
                                    statusTitle: self.accessibilityPermissionStatusTitle,
                                    actionTitle: self.accessibilityPermissionActionTitle
                                ) {
                                    self.openAccessibilitySettings()
                                }

                                if !self.isAccessibilityReady {
                                    Text(AppBrand.text("Already enabled it? FluidVoice will update when macOS confirms access."))
                                        .font(.fluidSystem(size: 12, weight: .medium))
                                        .foregroundStyle(self.theme.palette.secondaryText)
                                        .padding(.top, 2)
                                }
                            }
                            .frame(width: 632)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 34)
                        .padding(.bottom, 12)
                    }

                    self.cinematicFooter(
                        continueTitle: "Continue",
                        canContinue: self.canContinue
                    ) {
                        self.handlePrimaryAction()
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
            }
        }
    }

    private var playgroundStep: some View {
        GeometryReader { proxy in
            ZStack {
                VStack(spacing: 0) {
                    Color.clear.frame(height: FluidOnboardingLayout.progressReservedHeight)

                    OnboardingFittedContent(width: 760) {
                        VStack(spacing: 0) {
                            FluidOnboardingCompactAppIconMark()
                                .padding(.bottom, 22)

                            Text(AppBrand.text("FluidVoice is ready."))
                                .font(.fluidSystem(size: 28, weight: .semibold, role: .title))
                                .foregroundStyle(self.theme.palette.primaryText)
                                .multilineTextAlignment(.center)
                                .lineLimit(2)
                                .minimumScaleFactor(0.74)
                                .padding(.horizontal, 32)
                                .padding(.bottom, 14)

                            Text("Now let's try it out.")
                                .font(.fluidSystem(size: 15, weight: .medium))
                                .foregroundStyle(self.theme.palette.secondaryText)
                                .padding(.bottom, 28)

                            if let language = self.selectedOnboardingLanguage {
                                OnboardingTryoutStepView(
                                    finalText: Binding(
                                        get: { self.asr.finalText },
                                        set: { self.asr.finalText = $0 }
                                    ),
                                    language: language,
                                shortcuts: self.onboardingShortcuts,
                                    isReady: self.isPlaygroundReady,
                                    isRunning: self.asr.isRunning,
                                    isRecordingShortcut: self.isRecordingPrimaryShortcut,
                                    shortcutRecordingMessage: self.isRecordingPrimaryShortcut ? self.shortcutRecordingMessage : nil,
                                    onToggleShortcut: self.togglePrimaryShortcutRecording
                                )
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 34)
                        .padding(.bottom, 12)
                    }

                    self.cinematicFooter(
                        continueTitle: "Continue",
                        canContinue: self.canContinue,
                        continueAction: {
                            self.handlePrimaryAction()
                        },
                        skipTitle: "Skip",
                        canSkip: !self.asr.isRunning && !self.isRecordingAnyShortcut,
                        skipAction: {
                            let origin = self.settings.analyticsOnboardingOrigin
                            AnalyticsService.shared.skipOnboardingTryout(origin: origin)
                            self.settings.onboardingPlaygroundSkipped = true
                            self.goNext(outcome: .skipped)
                        }
                    )
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
            }
        }
    }

    private var microphoneActionButtonTitle: String {
        switch self.asr.micStatus {
        case .notDetermined:
            return "Allow"
        case .denied, .restricted:
            return "Open Settings"
        case .authorized:
            return "Allow"
        @unknown default:
            return "Open Settings"
        }
    }

    private var microphonePermissionSubtitle: String {
        switch self.asr.micStatus {
        case .authorized:
            return AppBrand.text("Choose the microphone you want FluidVoice to use.")
        case .notDetermined:
            return "Click Allow when macOS asks for microphone access."
        case .denied:
            return AppLocalization.format(
                "Enable %@ in System Settings > Privacy & Security > Microphone. You may need to allow access again after an update.",
                self.appDisplayName
            )
        case .restricted:
            return "Microphone access is restricted by system policy."
        @unknown default:
            return "Open Settings to check microphone access."
        }
    }

    private var accessibilityPermissionTitle: String {
        if self.isAccessibilityReady {
            return "Typing access is ready"
        }
        return self.accessibilitySetupInProgress ? "Finish Accessibility Access" : "Enable Accessibility Access"
    }

    private var accessibilityPermissionSubtitle: String {
        if self.isAccessibilityReady {
            return AppLocalization.format("%@ can place text into the app you're using.", self.appDisplayName)
        }
        if self.accessibilitySetupInProgress {
            return AppLocalization.format("Use the floating guide to drag %@ into the Accessibility apps list.", self.appDisplayName)
        }
        return AppLocalization.format("Open Settings, then use the floating guide to add %@.", self.appDisplayName)
    }

    private var appDisplayName: String {
        Bundle.main.fluidAppDisplayName
    }

    private var accessibilityPermissionStatusTitle: String {
        if self.isAccessibilityReady {
            return "Ready"
        }
        return self.accessibilitySetupInProgress ? "In Settings" : "Needed"
    }

    private var accessibilityPermissionActionTitle: String {
        self.accessibilitySetupInProgress ? "Show Guide" : "Open Settings"
    }

    private var otherModelRoutesToggleButton: some View {
        Button {
            self.toggleOtherModelRoutes()
        } label: {
            HStack(spacing: 6) {
                Text(AppLocalization.text(self.isShowingOtherModelRoutes ? "Hide other models" : "Show other models"))

                Image(systemName: self.isShowingOtherModelRoutes ? "chevron.up" : "chevron.down")
                    .font(.fluidSystem(size: 8, weight: .bold))
            }
            .font(.fluidSystem(size: 11, weight: .semibold))
            .foregroundStyle(self.theme.palette.secondaryText)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(
                Capsule()
                    .fill(self.theme.palette.primaryText.opacity(0.025))
                    .overlay(Capsule().stroke(self.theme.palette.primaryText.opacity(0.07), lineWidth: 1))
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .accessibilityLabel(self.isShowingOtherModelRoutes ? "Hide other models" : "Show other models")
    }

    private func toggleOtherModelRoutes() {
        self.isShowingOtherModelRoutes.toggle()
    }

    private func isOnboardingModelSelected(_ model: SettingsStore.SpeechModel) -> Bool {
        self.settings.selectedSpeechModel == model
    }

    private func isOnboardingModelReady(_ model: SettingsStore.SpeechModel) -> Bool {
        self.isOnboardingModelSelected(model) && self.asr.isAsrReady
    }

    private func isOnboardingRouteReady(_ route: VoiceEngineLanguageRoute) -> Bool {
        self.isRouteSelectedInSettings(route) && self.asr.isAsrReady
    }

    private func isOnboardingModelDownloaded(_ model: SettingsStore.SpeechModel) -> Bool {
        self.isOnboardingModelBundledOrInstalled(model) || (self.isOnboardingModelSelected(model) && (self.asr.isAsrReady || self.asr.modelsExistOnDisk))
    }

    private func isOnboardingModelBundledOrInstalled(_ model: SettingsStore.SpeechModel) -> Bool {
        self.installations.isInstalled(modelID: model.id)
    }

    private func isPreparingOnboardingModel(_ model: SettingsStore.SpeechModel) -> Bool {
        self.isOnboardingModelSelected(model) && (self.asr.isDownloadingModel || (self.asr.isLoadingModel && !self.asr.isAsrReady))
    }

    private func onboardingModelActionButtonTitle(isPreparing: Bool, isDownloaded: Bool, isReady: Bool) -> String {
        if isPreparing {
            if self.isImportingModel { return self.isCancellingModelImport ? "Cancelling…" : "Importing..." }
            return self.asr.isLoadingModel ? "Loading..." : "Downloading..."
        }
        if isReady {
            return "Active now"
        }
        if isDownloaded {
            return "Activate"
        }
        return "Download & Activate"
    }

    private func prepareOnboardingRoute(_ route: VoiceEngineLanguageRoute) {
        guard self.installations.canUseModelActions, !self.asr.isRunning, self.asr.activeExclusiveActivity == nil,
              !self.isModelPreparationInProgress, self.uninstallingModelRouteID == nil else { return }

        let importDirectory: URL?
        if route.model.requiresFolderImport, !self.isOnboardingModelDownloaded(route.model) {
            guard let directory = SpeechModelImportFolderPicker.chooseFolder(for: route.model) else { return }
            importDirectory = directory
        } else {
            importDirectory = nil
        }
        // A modal picker pumps the run loop; recheck before starting the common import operation.
        guard self.installations.canUseModelActions, !self.asr.isRunning,
              self.asr.activeExclusiveActivity == nil, !self.isModelPreparationInProgress,
              self.uninstallingModelRouteID == nil else { return }

        self.modelPreparationTask?.cancel()
        self.preparingModelRouteID = route.id
        self.isImportingModel = importDirectory != nil
        self.isCancellingModelImport = false

        self.modelPreparationTask = Task { @MainActor in
            defer {
                self.preparingModelRouteID = nil
                self.isImportingModel = false
                self.isCancellingModelImport = false
                self.modelPreparationTask = nil
            }

            do {
                try Task.checkCancellation()
                if let directory = importDirectory {
                    try await self.asr.importModel(route.model, from: directory)
                    self.isImportingModel = false
                }
                try Task.checkCancellation()
                self.selectOnboardingRoute(route)
                try await self.asr.ensureAsrReady(source: .onboarding)
            } catch is CancellationError {
                DebugLogger.shared.info("Cancelled onboarding voice model setup for \(route.model.displayName)", source: "OnboardingFlowView")
            } catch {
                DebugLogger.shared.error("Failed to prepare onboarding voice model \(route.model.displayName): \(error)", source: "OnboardingFlowView")
                // Surface the failure in the UI instead of only logging it, so the user
                // isn't stuck at a disabled button. The shared ContentView alert (bound to
                // asr.showError) presents this during onboarding. See #355.
                guard !Task.isCancelled else { return }
                self.asr.errorTitle = AppLocalization.text(self.isImportingModel ? "Model Import Failed" : "Voice Model Setup Failed")
                self.asr.errorMessage = error.localizedDescription
                self.asr.showError = true
            }
            guard !Task.isCancelled else { return }
            if importDirectory == nil { await self.asr.checkIfModelsExistAsync() }
        }
    }

    private func cancelOnboardingModelPreparation() {
        self.modelPreparationTask?.cancel()
        if self.isImportingModel {
            self.isCancellingModelImport = true
            return
        }
        if self.asr.hasActiveModelDownload {
            self.asr.cancelModelDownload()
        } else {
            self.asr.cancelModelPreparation()
        }
    }

    private func uninstallOnboardingRoute(_ route: VoiceEngineLanguageRoute) {
        guard self.installations.canUseModelActions, !self.asr.isRunning, !self.isModelPreparationInProgress, self.uninstallingModelRouteID == nil else { return }

        self.uninstallingModelRouteID = route.id

        Task { @MainActor in
            defer {
                self.uninstallingModelRouteID = nil
            }

            do {
                try await self.asr.clearModelCache(for: route.model)
                await self.asr.checkIfModelsExistAsync()
            } catch {
                DebugLogger.shared.error("Failed to delete onboarding voice model \(route.model.displayName): \(error)", source: "OnboardingFlowView")
                self.asr.errorTitle = "Model Delete Failed"
                self.asr.errorMessage = error.localizedDescription
                self.asr.showError = true
            }
        }
    }

    private func onboardingRouteCard(
        for route: VoiceEngineLanguageRoute,
        enablesHover: Bool = true
    ) -> some View {
        let model = route.model
        let isCompactModel = [.fluidParakeetMini, .fluidParakeetPico, .fluidParakeetPro].contains(model)
        let isSelected = self.isOnboardingRouteSelected(route)
        let isHovered = enablesHover && self.hoveredModelRouteID == route.id
        let isRouteActiveInSettings = self.isRouteSelectedInSettings(route)
        let isDownloaded = self.isOnboardingModelBundledOrInstalled(model) || (isRouteActiveInSettings && (self.asr.isAsrReady || self.asr.modelsExistOnDisk))
        let isPreparing = self.preparingModelRouteID == route.id || self.asr.downloadingModelId == model.id || (isRouteActiveInSettings && (self.asr.isDownloadingModel || (self.asr.isLoadingModel && !self.asr.isAsrReady)))
        let isReady = self.isOnboardingRouteReady(route)
        let isUninstalling = self.uninstallingModelRouteID == route.id
        let areModelActionsBlocked = !self.installations.canUseModelActions || self.asr.isRunning || self.uninstallingModelRouteID != nil || self.preparingModelRouteID != nil || isPreparing || self.isModelPreparationInProgress
        let isBuiltInAppleModel = model == .appleSpeech || model == .appleSpeechAnalyzer
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let cardFill = isHovered
            ? self.theme.palette.elevatedCardBackground
            : self.theme.palette.cardBackground

        return VStack(alignment: .leading, spacing: isCompactModel ? self.theme.metrics.spacing.sm : 10) {
            HStack(alignment: .top, spacing: 10) {
                SpeechModelProviderMark(
                    presentation: model.provider.presentation,
                    providerColor: Color(hex: model.brandColorHex),
                    size: 22
                )
                Text(LocalizedStringKey(self.onboardingModelTitle(for: model)))
                    .font(self.theme.typography.sectionTitle)
                    .foregroundStyle(self.theme.palette.primaryText)
                    .lineLimit(2)
                    .minimumScaleFactor(0.82)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 8)

                Image(systemName: "info.circle")
                    .font(self.theme.typography.sectionTitle)
                    .foregroundStyle(self.theme.palette.secondaryText)
                    .frame(width: 24, height: 24)
                    .contentShape(Circle())
                    .accessibilityLabel(self.onboardingModelTooltip(for: route))
                    .onHover { isHovered in
                        self.hoveredModelInfoRouteID = isHovered ? route.id : nil
                    }
            }
            .frame(height: 38, alignment: .top)

            if isCompactModel {
                Text(AppLocalization.text(model.languageSupport))
                    .font(self.theme.typography.bodySmallStrong)
                    .foregroundStyle(self.theme.palette.secondaryText)
            }

            self.onboardingModelMetadataRow(badgeText: route.badgeText)

            if model.hasPerformanceRatings {
                self.onboardingModelFeaturePanel(for: model)
            } else {
                Text(LocalizedStringKey(model.cardDescription))
                    .font(self.theme.typography.bodySmall)
                    .foregroundStyle(self.theme.palette.secondaryText)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)

            Divider()
                .overlay(self.theme.palette.primaryText.opacity(0.10))

            HStack(spacing: 10) {
                Image(systemName: "internaldrive")
                    .font(self.theme.typography.sectionTitle)
                    .foregroundStyle(self.theme.palette.secondaryText)
                    .frame(width: 22)

                Text("Download size")
                    .font(self.theme.typography.bodySmallStrong)
                    .foregroundStyle(self.theme.palette.secondaryText)

                Spacer()

                Text(LocalizedStringKey(self.installations.latestDescriptors[model.id]?.downloadSize ?? model.downloadSize))
                    .font(self.theme.typography.bodySmallStrong)
                    .foregroundStyle(self.theme.palette.primaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.80)
            }

            if isPreparing || isUninstalling {
                HStack(spacing: 8) {
                    self.onboardingModelPreparationStatus(isUninstalling: isUninstalling)

                    if isPreparing {
                        self.onboardingModelActionButton(
                            id: "\(route.id)-cancel",
                            title: self.isCancellingModelImport || self.asr.isCancellingModelPreparation || self.asr.isCancellingModelDownload ? "Cancelling…" : "Cancel",
                            systemImage: "xmark",
                            tone: .secondary,
                            width: 104,
                            isDisabled: self.isCancellingModelImport || self.asr.isCancellingModelPreparation || self.asr.isCancellingModelDownload
                        ) {
                            self.cancelOnboardingModelPreparation()
                        }
                    }
                }
                .frame(height: 42, alignment: .center)
            } else if isDownloaded, isBuiltInAppleModel {
                self.onboardingModelActionButton(
                    id: "\(route.id)-activate",
                    title: self.onboardingModelActionButtonTitle(isPreparing: false, isDownloaded: true, isReady: isReady),
                    systemImage: isReady ? "checkmark" : "bolt.fill",
                    tone: .primary,
                    width: nil,
                    isDisabled: areModelActionsBlocked || isReady
                ) {
                    self.prepareOnboardingRoute(route)
                }
            } else if !self.installations.canUseModelActions {
                if self.installations.isChecking {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Checking downloads…").font(self.theme.typography.bodySmall)
                    }
                } else {
                    self.onboardingModelActionButton(
                        id: "\(route.id)-retry-check",
                        title: "Retry check",
                        systemImage: "arrow.clockwise",
                        tone: .primary,
                        width: nil,
                        isDisabled: false
                    ) { self.installations.refresh() }
                }
            } else if isDownloaded {
                let hasUpdate = self.installations.updateAvailableIDs.contains(model.id)
                HStack(spacing: 8) {
                    if hasUpdate {
                        self.onboardingModelActionButton(
                            id: "\(route.id)-update",
                            title: "Update",
                            systemImage: "arrow.down.circle",
                            tone: .update,
                            width: 84,
                            isDisabled: areModelActionsBlocked
                        ) { self.updateOnboardingRoute(route) }
                    }
                    self.onboardingModelActionButton(
                        id: "\(route.id)-activate",
                        title: hasUpdate && isReady ? "Active" : self.onboardingModelActionButtonTitle(isPreparing: false, isDownloaded: true, isReady: isReady),
                        systemImage: isReady ? "checkmark" : "bolt.fill",
                        tone: hasUpdate ? .secondary : .primary,
                        width: hasUpdate ? 88 : 124,
                        isDisabled: areModelActionsBlocked || isReady
                    ) { self.prepareOnboardingRoute(route) }
                    self.onboardingModelActionButton(
                        id: "\(route.id)-uninstall",
                        title: "Delete",
                        systemImage: "trash",
                        tone: .destructive,
                        width: hasUpdate ? 72 : 124,
                        isDisabled: areModelActionsBlocked
                    ) { self.uninstallOnboardingRoute(route) }
                }
            } else {
                self.onboardingModelActionButton(
                    id: "\(route.id)-download-activate",
                    title: model.requiresFolderImport ? "Import & Activate" : self.onboardingModelActionButtonTitle(isPreparing: false, isDownloaded: false, isReady: false),
                    systemImage: model.requiresFolderImport ? "folder.badge.plus" : "arrow.down.circle.fill",
                    tone: .primary,
                    width: nil,
                    isDisabled: areModelActionsBlocked
                ) {
                    self.prepareOnboardingRoute(route)
                }
            }
        }
        .padding(16)
        .frame(width: 292, height: 292, alignment: .topLeading)
        .background(
            shape
                .fill(cardFill)
                .overlay(
                    shape.stroke(
                        isSelected
                            ? self.theme.palette.accent.opacity(isHovered ? 0.92 : 0.78)
                            : (isHovered ? self.theme.palette.primaryText.opacity(0.20) : self.theme.palette.primaryText.opacity(0.10)),
                        lineWidth: isSelected ? 1.4 : 1
                    )
                )
        )
        .shadow(color: Color.black.opacity(0.34), radius: isHovered ? 20 : 14, x: 0, y: isHovered ? 12 : 8)
        .contentShape(shape)
        .overlay(alignment: .topTrailing) {
            if self.hoveredModelInfoRouteID == route.id {
                OnboardingModelInfoTooltip(text: self.onboardingModelTooltip(for: route), font: self.theme.typography.caption)
                    .padding(.top, 46)
                    .padding(.trailing, 16)
            }
        }
        .onTapGesture {
            guard !areModelActionsBlocked, !self.isModelPreparationInProgress else { return }
            self.selectOnboardingRoute(route)
        }
        .onHover { isHovered in
            guard enablesHover else { return }
            self.setHoveredModelRoute(isHovered ? route.id : nil)
        }
    }

    private func onboardingModelFeaturePanel(for model: SettingsStore.SpeechModel) -> some View {
        VStack(spacing: 10) {
            self.onboardingModelMetricRow(
                fillPercent: model.speedPercent,
                color: .yellow,
                secondaryColor: .orange,
                icon: "bolt.fill",
                label: "Speed"
            )

            self.onboardingModelMetricRow(
                fillPercent: model.accuracyPercent,
                color: Color.fluidGreen,
                secondaryColor: .cyan,
                icon: "target",
                label: "Accuracy"
            )
        }
        .padding(.vertical, 2)
        .help("Relative ratings for comparing models, not measured transcription accuracy.")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Speed \(Int(model.speedPercent * 100)) percent. Accuracy \(Int(model.accuracyPercent * 100)) percent.")
    }

    private func onboardingModelPreparationStatus(isUninstalling: Bool) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            if self.isCancellingModelImport || self.asr.isCancellingModelPreparation || self.asr.isCancellingModelDownload {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .fixedSize()

                    Text("Cancelling...")
                        .font(self.theme.typography.captionStrong)
                        .foregroundStyle(self.theme.palette.secondaryText)
                }
            } else if self.asr.isDownloadingModel || self.asr.hasActiveModelDownload,
                      self.asr.modelPreparationPhase == .downloading,
                      let progress = self.asr.downloadProgress
            {
                ProgressView(value: progress)
                    .tint(self.theme.palette.accent)

                HStack(spacing: 6) {
                    Text(AppLocalization.text(self.asr.modelPreparationStatusText))
                        .font(self.theme.typography.captionStrong)
                        .foregroundStyle(self.theme.palette.secondaryText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .fixedSize()

                    Text(AppLocalization.text(
                        isUninstalling
                            ? "Deleting..."
                            : (self.isImportingModel ? "Importing..." : self.asr.modelPreparationStatusText)
                    ))
                    .font(self.theme.typography.captionStrong)
                    .foregroundStyle(self.theme.palette.secondaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func onboardingModelMetadataRow(badgeText: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let badgeText {
                Label(badgeText, systemImage: "checkmark.seal.fill")
                    .font(self.theme.typography.badge)
                    .foregroundStyle(self.theme.palette.readableText(self.theme.palette.success))
                    .labelStyle(.titleAndIcon)
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
            }
        }
        .frame(height: badgeText == nil ? 0 : 18, alignment: .leading)
    }

    private func onboardingModelMetricRow(
        fillPercent: Double,
        color: Color,
        secondaryColor: Color,
        icon: String,
        label: String
    ) -> some View {
        let clampedFill = min(max(fillPercent, 0), 1)

        return HStack(spacing: 10) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(self.theme.typography.captionStrong)
                    .foregroundStyle(self.theme.palette.readableText(color))

                Text(AppLocalization.text(label))
                    .font(self.theme.typography.captionStrong)
                    .foregroundStyle(self.theme.palette.secondaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
            }
            .frame(width: 86, alignment: .leading)

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(self.theme.palette.primaryText.opacity(0.075))

                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [color, secondaryColor],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                        .frame(width: max(8, proxy.size.width * CGFloat(clampedFill)))
                        .overlay(
                            Capsule()
                                .fill(
                                    LinearGradient(
                                        colors: [
                                            self.theme.palette.primaryText.opacity(0.24),
                                            Color.clear,
                                        ],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                )
                        )
                }
            }
            .frame(height: 9)

            Text("\(Int(fillPercent * 100))%")
                .font(self.theme.typography.bodySmallStrong)
                .foregroundStyle(fillPercent > 0 ? color : self.theme.palette.secondaryText)
                .lineLimit(1)
                .minimumScaleFactor(0.82)
                .contentTransition(.numericText())
                .frame(width: 46, alignment: .trailing)
        }
        .frame(height: 18)
    }

    private func onboardingModelActionButton(
        id: String,
        title: String,
        systemImage: String,
        tone: OnboardingPillButtonTone = .primary,
        width: CGFloat?,
        isDisabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let isHovered = self.hoveredModelActionButtonID == id && !isDisabled

        return self.onboardingPillButton(
            configuration: OnboardingPillButtonConfiguration(
                title: title,
                systemImage: systemImage,
                tone: tone,
                width: width,
                height: 36,
                fontSize: 12,
                iconSize: 14,
                isHovered: isHovered,
                isEnabled: !isDisabled
            ),
            action: action
        ) { isHovered in
            self.setHoveredModelActionButton(isHovered ? id : nil)
        }
    }

    private func onboardingPillButton(
        configuration: OnboardingPillButtonConfiguration,
        action: @escaping () -> Void,
        onHover: @escaping (Bool) -> Void
    ) -> some View {
        let shape = Capsule()
        let accentColor: Color = switch configuration.tone {
        case .destructive: .red
        case .update: .orange
        default: self.theme.palette.accent
        }
        let isFilledTone = configuration.tone != .secondary
        let fillColor: Color = {
            guard configuration.isEnabled else {
                return self.theme.palette.primaryText.opacity(0.045)
            }
            switch configuration.tone {
            case .primary, .destructive, .update:
                return accentColor
            case .secondary:
                return self.theme.palette.primaryText.opacity(configuration.isHovered ? 0.11 : 0.07)
            }
        }()
        let borderColor: Color = {
            guard configuration.isEnabled else { return self.theme.palette.cardBorder }
            switch configuration.tone {
            case .primary, .destructive, .update:
                return self.theme.palette.primaryText.opacity(configuration.isHovered && configuration.isEnabled ? 0.30 : 0)
            case .secondary:
                return configuration.isHovered && configuration.isEnabled ? self.theme.palette.accent.opacity(0.30) : self.theme.palette.primaryText.opacity(0.07)
            }
        }()
        let foregroundColor: Color = {
            guard configuration.isEnabled else { return self.theme.palette.primaryText }
            let color = configuration.tone == .primary ? self.theme.palette.accentForeground
                : (isFilledTone ? Color.white : self.theme.palette.primaryText)
            return color.opacity(isFilledTone ? 1.0 : (configuration.isHovered ? 0.94 : 0.78))
        }()
        let shadowOpacity: Double = {
            guard configuration.isEnabled else { return 0 }
            switch configuration.tone {
            case .primary, .destructive, .update:
                return configuration.isHovered ? 0.56 : 0.26
            case .secondary:
                return configuration.isHovered ? 0.08 : 0
            }
        }()
        let ringOpacity: Double = configuration.isHovered && configuration.isEnabled ? 0.50 : 0

        return Button {
            action()
        } label: {
            HStack(spacing: configuration.systemImage == nil ? 0 : 8) {
                if let systemImage = configuration.systemImage {
                    Image(systemName: systemImage)
                        .font(.fluidSystem(size: configuration.iconSize, weight: .bold))
                }

                Text(LocalizedStringKey(configuration.title))
                    .font(.fluidSystem(size: configuration.fontSize, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
            }
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, configuration.growsWithTitle ? 16 : 0)
            .frame(width: configuration.growsWithTitle ? nil : configuration.width, height: configuration.height)
            .frame(minWidth: configuration.growsWithTitle ? configuration.width : nil, maxWidth: configuration.width == nil ? .infinity : nil)
            .background(
                shape
                    .fill(fillColor)
                    .overlay(shape.fill(self.theme.palette.primaryText.opacity(isFilledTone && configuration.isHovered && configuration.isEnabled ? 0.10 : 0)))
                    .overlay(shape.stroke(borderColor, lineWidth: configuration.isHovered && configuration.isEnabled ? 1.2 : 1))
                    .overlay(
                        shape
                            .stroke(accentColor.opacity(ringOpacity), lineWidth: configuration.isHovered && configuration.isEnabled ? 1.4 : 1)
                            .padding(-2)
                    )
                    .shadow(
                        color: accentColor.opacity(shadowOpacity),
                        radius: configuration.isHovered && configuration.isEnabled ? 16 : 9,
                        x: 0,
                        y: configuration.isHovered && configuration.isEnabled ? 6 : 3
                    )
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .focusable(false)
        .contentShape(shape)
        .disabled(!configuration.isEnabled)
        .onHover { isHovered in
            onHover(isHovered && configuration.isEnabled)
        }
    }

    private func onboardingModelTooltip(for route: VoiceEngineLanguageRoute) -> String {
        let model = route.model
        let downloadSize = AppLocalization.text(self.installations.latestDescriptors[model.id]?.downloadSize ?? model.downloadSize, locale: self.locale)
        let credit = model.creditLine.map { "\n\(AppLocalization.text($0, locale: self.locale))" } ?? ""
        return "\(self.onboardingModelSubtitle(for: model)) - \(downloadSize)\n\(AppLocalization.text(model.cardDescription))\(credit)"
    }

    private func onboardingModelTitle(for model: SettingsStore.SpeechModel) -> String {
        model.humanReadableName
    }

    private func onboardingModelSubtitle(for model: SettingsStore.SpeechModel) -> String {
        switch model {
        case .parakeetTDT:
            return "Parakeet v3"
        case .parakeetTDTv2:
            return "Parakeet v2"
        case .fluidParakeetMini, .fluidParakeetPico, .fluidParakeetPro:
            return model.displayName
        case .parakeetRealtime:
            return "Parakeet Flash"
        case .cohereTranscribeSixBit:
            return "Cohere"
        case .cohereV2, .cohereV2Nano:
            return model.displayName
        case .nemotronStreaming:
            return "Nemotron Streaming"
        case .nemotronOffline:
            return "Nemotron Offline"
        case .whisperTiny, .whisperBase, .whisperSmall, .whisperMedium, .whisperLarge:
            return "Whisper"
        default:
            return model.displayName
        }
    }

    private func permissionRow(
        stepNumber: Int,
        title: String,
        subtitle: String,
        systemImage: String,
        isReady: Bool,
        statusTitle: String? = nil,
        actionTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let resolvedStatusTitle = statusTitle ?? (isReady ? "Ready" : "Needed")

        return HStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(self.theme.palette.elevatedCardBackground)
                    .frame(width: 46, height: 46)

                if isReady {
                    Image(systemName: "checkmark")
                        .font(.fluidSystem(size: 17, weight: .bold))
                        .foregroundStyle(self.theme.palette.readableText(self.theme.palette.success))
                } else {
                    VStack(spacing: 1) {
                        Image(systemName: systemImage)
                            .font(.fluidSystem(size: 14, weight: .bold))

                        Text("\(stepNumber)")
                            .font(.fluidSystem(size: 10, weight: .bold))
                    }
                    .foregroundStyle(self.theme.palette.accentText)
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(LocalizedStringKey(title))
                    .font(.fluidSystem(size: 17, weight: .semibold))
                    .foregroundStyle(self.theme.palette.primaryText)
                    .fixedSize(horizontal: false, vertical: true)

                Text(LocalizedStringKey(resolvedStatusTitle))
                    .font(.fluidSystem(size: 10, weight: .bold))
                    .foregroundStyle(isReady ? self.theme.palette.readableText(self.theme.palette.success) : self.theme.palette.accentText)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        Capsule()
                            .fill(self.theme.palette.elevatedCardBackground)
                    )

                Text(LocalizedStringKey(subtitle))
                    .font(.fluidSystem(size: 12, weight: .medium))
                    .foregroundStyle(self.theme.palette.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer()

            if !isReady {
                let actionIcon = ["Open Settings", "Show Guide"].contains(actionTitle) ? "arrow.up.right" : "hand.tap.fill"
                let buttonID = "permission-\(stepNumber)"

                self.onboardingPillButton(
                    configuration: OnboardingPillButtonConfiguration(
                        title: actionTitle,
                        systemImage: actionIcon,
                        tone: .primary,
                        width: 140,
                        height: 40,
                        fontSize: 13,
                        iconSize: 11,
                        isHovered: self.hoveredPermissionButtonID == buttonID,
                        isEnabled: true,
                        growsWithTitle: true
                    ),
                    action: action
                ) { isHovered in
                    self.setHoveredPermissionButton(isHovered ? buttonID : nil)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .frame(minHeight: 88)
        .background(
            shape
                .fill(self.theme.palette.primaryText.opacity(isReady ? 0.045 : 0.070))
                .overlay(
                    shape.stroke(
                        isReady ? Color.green.opacity(0.18) : self.theme.palette.accent.opacity(0.26),
                        lineWidth: 1
                    )
                )
        )
    }

    private func isRouteModelAndLanguageSettingsSelected(_ route: VoiceEngineLanguageRoute) -> Bool {
        guard route.model == self.settings.selectedSpeechModel else {
            return false
        }

        switch route.binding {
        case .automatic, .whisper:
            return true
        case let .appleSpeech(localeIdentifier):
            return self.settings.selectedAppleSpeechLocaleIdentifier == localeIdentifier
        case let .cohere(language):
            return self.settings.selectedCohereLanguage == language
        case let .cohereV2(language):
            return self.settings.selectedCohereV2Language == language
        case let .nemotron(language):
            return self.settings.selectedNemotronLanguage == language
        }
    }

    private func selectOnboardingRoute(_ route: VoiceEngineLanguageRoute) {
        let oldModel = self.settings.selectedSpeechModel
        let oldAppleSpeechLocaleIdentifier = self.settings.selectedAppleSpeechLocaleIdentifier
        let oldCohereLanguage = self.settings.selectedCohereLanguage
        let oldCohereV2Language = self.settings.selectedCohereV2Language
        let oldNemotronLanguage = self.settings.selectedNemotronLanguage

        self.selectedModelRouteID = route.id
        VoiceEngineLanguageCatalog.apply(route, to: self.settings)

        let languageChanged: Bool
        switch route.binding {
        case .automatic, .whisper:
            languageChanged = false
        case .appleSpeech:
            languageChanged = oldAppleSpeechLocaleIdentifier != self.settings.selectedAppleSpeechLocaleIdentifier
        case .cohere:
            languageChanged = oldCohereLanguage != self.settings.selectedCohereLanguage
        case .cohereV2:
            languageChanged = oldCohereV2Language != self.settings.selectedCohereV2Language
        case .nemotron:
            languageChanged = oldNemotronLanguage != self.settings.selectedNemotronLanguage
        }

        if oldModel != self.settings.selectedSpeechModel || languageChanged {
            self.resetTryoutValidationForSetupChange()
            self.asr.resetTranscriptionProvider()
        }
    }

    private func setHoveredModelRoute(_ routeID: String?) {
        guard self.hoveredModelRouteID != routeID else { return }
        if self.reduceMotion {
            self.hoveredModelRouteID = routeID
        } else {
            withAnimation(.easeOut(duration: 0.14)) {
                self.hoveredModelRouteID = routeID
            }
        }
    }

    private func setHoveredModelActionButton(_ buttonID: String?) {
        guard self.hoveredModelActionButtonID != buttonID else { return }
        if self.reduceMotion {
            self.hoveredModelActionButtonID = buttonID
        } else {
            withAnimation(.easeOut(duration: 0.14)) {
                self.hoveredModelActionButtonID = buttonID
            }
        }
    }

    private func setHoveredPermissionButton(_ buttonID: String?) {
        guard self.hoveredPermissionButtonID != buttonID else { return }
        if self.reduceMotion {
            self.hoveredPermissionButtonID = buttonID
        } else {
            withAnimation(.easeOut(duration: 0.14)) {
                self.hoveredPermissionButtonID = buttonID
            }
        }
    }

    private func togglePrimaryShortcutRecording() {
        guard !self.asr.isRunning else { return }
        if self.isRecordingPrimaryShortcut {
            self.activeShortcutRecordingTarget = nil
            self.shortcutRecordingMessage = nil
        } else {
            self.shortcutRecordingMessage = nil
            self.activeShortcutRecordingTarget = .primaryDictation(.replace(0))
        }
    }

    private func resetTryoutValidationForSetupChange() {
        self.settings.onboardingPlaygroundValidated = false
        self.settings.onboardingPlaygroundSkipped = false
        self.settings.playgroundUsed = false
        self.asr.finalText = ""
    }

    private func handleMicrophoneAction() {
        self.asr.requestMicAccess()
    }

    /// A fading step keeps its buttons and shortcuts until it leaves; bind them to the step that drew them.
    private func forThisStep(_ action: @escaping () -> Void) -> () -> Void {
        let step = self.step
        return {
            guard self.step == step else { return }
            action()
        }
    }

    private func startOwnerVoiceEnrollment() {
        guard self.step == .ownerVoice, !self.isOwnerVoiceBusy,
              PrivateProfileStorage.acceptsNewWork, PrivateProfileStorage.isReadable(self.ownerVoiceProfile) else { return }
        // The permission page owns a live microphone preview. Join its stop before
        // the shared voice transaction acquires the same application audio lease.
        self.stopOnboardingMicrophonePreview()
        let previewStop = self.microphonePreviewTask
        let microphone = self.onboardingInputDevices.first { $0.uid == self.selectedOnboardingInputUID }.map {
            MeetingMicrophoneIdentity(captureDeviceID: $0.uid, coreAudioUID: $0.uid, displayName: $0.name)
        }
        self.ownerVoiceStartTask = Task { @MainActor in
            defer { self.ownerVoiceStartTask = nil }
            await previewStop?.value
            guard !Task.isCancelled, self.isOnboardingFlowVisible, self.step == .ownerVoice,
                  PrivateProfileStorage.acceptsNewWork, PrivateProfileStorage.isReadable(self.ownerVoiceProfile) else { return }
            self.ownerVoiceSpeechModelToRestore = self.settings.selectedSpeechModel
            self.ownerVoice.start(microphone: microphone)
        }
    }

    private func cancelOwnerVoiceEnrollment() {
        self.ownerVoiceStartTask?.cancel()
        self.ownerVoiceSpeechRestoreTask?.cancel()
        self.ownerVoice.cancel()
    }

    private func cancelOwnerVoiceWorkForConceal() {
        self.ownerVoiceStartTask?.cancel()
        self.ownerVoiceSpeechRestoreTask?.cancel()
        self.ownerVoiceSpeechModelToRestore = nil
        // An admitted capture remains owned by the shared transaction and root Stop.
    }

    private func restoreSpeechAfterOwnerVoiceIfNeeded() {
        guard self.ownerVoiceSpeechRestoreTask == nil, let model = self.ownerVoiceSpeechModelToRestore else { return }
        let profile = self.ownerVoiceProfile
        guard self.isOnboardingFlowVisible, self.step == .ownerVoice,
              self.settings.selectedSpeechModel == model, PrivateProfileStorage.acceptsNewWork,
              PrivateProfileStorage.isReadable(profile) else {
            self.ownerVoiceSpeechModelToRestore = nil
            return
        }
        guard !self.asr.isAsrReady else { self.ownerVoiceSpeechModelToRestore = nil; return }
        // Shared audio handback may leave ASR cold while optional AI preparation holds
        // ordinary residency. Use normal onboarding readiness after enrollment has joined.
        self.ownerVoiceSpeechRestoreTask = Task { @MainActor in
            defer { self.ownerVoiceSpeechRestoreTask = nil }
            do {
                try Task.checkCancellation()
                guard self.isOnboardingFlowVisible, self.step == .ownerVoice,
                      self.settings.selectedSpeechModel == model, PrivateProfileStorage.acceptsNewWork,
                      PrivateProfileStorage.isReadable(profile) else { return }
                try await self.asr.ensureAsrReady(source: .onboarding)
                try Task.checkCancellation()
                if self.settings.selectedSpeechModel == model, PrivateProfileStorage.acceptsNewWork,
                   PrivateProfileStorage.isReadable(profile) { self.ownerVoiceSpeechModelToRestore = nil }
            } catch {
                guard !Task.isCancelled, self.isOnboardingFlowVisible, self.step == .ownerVoice,
                      self.settings.selectedSpeechModel == model, PrivateProfileStorage.acceptsNewWork,
                      PrivateProfileStorage.isReadable(profile) else { return }
                self.asr.errorTitle = AppLocalization.text("Voice Model Setup Failed")
                self.asr.errorMessage = error.localizedDescription
                self.asr.showError = true
            }
        }
    }

    private func goBack() {
        self.activeShortcutRecordingTarget = nil
        self.shortcutRecordingMessage = nil
        guard !self.isAccountBusy, !self.isOwnerVoiceBusy else { return }
        self.currentStep = DesktopOnboardingNavigation.previous(before: self.currentStep, includesAccount: self.includesAccountStep)
    }

    private func goNext(outcome: AnalyticsOnboardingOutcome = .continued) {
        guard !self.isOwnerVoiceBusy else { return }
        if self.step == .ownerVoice, self.ownerVoiceSpeechModelToRestore != nil, !self.asr.isAsrReady {
            self.restoreSpeechAfterOwnerVoiceIfNeeded()
            return
        }
        self.completeCurrentStep(outcome: outcome)
        self.activeShortcutRecordingTarget = nil
        self.shortcutRecordingMessage = nil
        self.currentStep = DesktopOnboardingNavigation.next(after: self.currentStep, includesAccount: self.includesAccountStep)
    }

    private func handlePrimaryAction() {
        guard !self.isModelPreparationInProgress else {
            return
        }

        if self.step == .language, let route = self.selectedOnboardingRoute {
            self.selectOnboardingRoute(route)
        }

        if self.step == .meetingLocation {
            self.finishLocationStep(outcome: .completed)
            return
        }
        if self.step == .account {
            self.finishAccountStep()
            return
        }
        if self.step == .aiEnhancement, !self.isAIReady { return }
        self.goNext()
    }

    private func finishLocationStep(outcome: AnalyticsOnboardingOutcome) {
        if self.includesAccountStep {
            self.goNext(outcome: outcome)
            return
        }
        let origin = self.settings.analyticsOnboardingOrigin
        self.finishOnboardingAtGettingStarted()
        self.completeCurrentStep(
            outcome: outcome,
            origin: origin,
            completesFlow: self.settings.onboardingCompleted
        )
    }

    private func finishAccountStep() {
        guard !self.isAccountBusy else { return }
        if self.accountSession.state != .signedIn {
            // Also join a restore that still projects signedOut and retry any failed cleanup.
            self.isLeavingAccountAsGuest = true
            Task { @MainActor in
                let generation = await DesktopAccountGuestContinuation.prepare(using: self.accountSession)
                self.isLeavingAccountAsGuest = false
                guard self.step == .account, let generation,
                      DesktopAccountGuestContinuation.isCurrent(generation, using: self.accountSession) else { return }
                self.completeAccountStep(outcome: .skipped)
            }
        } else {
            guard let context = self.accountSession.context, self.accountSession.isCurrent(context) else { return }
            self.completeAccountStep(outcome: .completed)
        }
    }

    private func completeAccountStep(outcome: AnalyticsOnboardingOutcome) {
        let origin = self.settings.analyticsOnboardingOrigin
        self.finishOnboardingAtGettingStarted()
        self.completeCurrentStep(outcome: outcome, origin: origin, completesFlow: self.settings.onboardingCompleted)
    }

    private func completeCurrentStep(
        outcome: AnalyticsOnboardingOutcome,
        origin: AnalyticsOnboardingOrigin? = nil,
        completesFlow: Bool = false
    ) {
        AnalyticsService.shared.recordOnboardingStepCompleted(
            self.step.analyticsStep,
            outcome: outcome,
            origin: origin ?? self.settings.analyticsOnboardingOrigin,
            completesFlow: completesFlow
        )
    }
}

private extension OnboardingFlowView {
    @ViewBuilder
    var voiceModelContinueHint: some View {
        if self.isModelPreparationInProgress {
            Text("Continue when the voice model is ready.")
                .font(self.theme.typography.captionStrong)
                .foregroundStyle(self.theme.look.highlightText)
                .multilineTextAlignment(.trailing)
                .padding(.trailing, self.theme.metrics.spacing.sm)
        }
    }

    func updateOnboardingRoute(_ route: VoiceEngineLanguageRoute) {
        guard self.installations.canUseModelActions, !self.asr.isRunning,
              self.asr.activeExclusiveActivity == nil, !self.isModelPreparationInProgress,
              self.uninstallingModelRouteID == nil
        else { return }
        self.preparingModelRouteID = route.id
        self.modelPreparationTask = Task { @MainActor in
            defer { self.preparingModelRouteID = nil; self.modelPreparationTask = nil }
            do {
                try await self.asr.downloadModel(route.model, source: .onboarding, updateWeights: true, progressHandler: nil)
            } catch is CancellationError {
                // The retained installation remains available.
            } catch {
                if let failure = error as? ParakeetArchiveDownloader.DownloadError, case .replacementCleanupFailed = failure {
                    self.asr.errorTitle = "Model Updated"
                } else {
                    self.asr.errorTitle = "Model Update Failed"
                }
                self.asr.errorMessage = error.localizedDescription
                self.asr.showError = true
            }
        }
    }

    var aiEnhancementStep: some View {
        OnboardingAIEnhancementStepView(
            setup: self.aiSetup,
            finalText: Binding(
                get: { self.asr.finalText },
                set: { self.asr.finalText = $0 }
            ),
            shortcuts: self.onboardingShortcuts,
            isRunning: self.asr.isRunning || self.asr.isStarting,
            isListening: self.asr.isRunning,
            isRecordingShortcut: self.isRecordingPrimaryShortcut,
            onBack: self.forThisStep { self.goBack() },
            onSkip: self.forThisStep {
                self.markAISkipped()
                self.goNext(outcome: .skipped)
            },
            onFinishSetup: self.forThisStep {
                self.goNext(outcome: .completed)
            }
        )
    }

    private var ownerVoiceStep: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                Color.clear.frame(height: FluidOnboardingLayout.progressReservedHeight)
                OnboardingFittedContent(width: 760) {
                    VStack(spacing: self.theme.metrics.spacing.lg) {
                        FluidOnboardingCompactAppIconMark()
                            .padding(.bottom, self.theme.metrics.spacing.sm)
                        Text(AppLocalization.text("My voice"))
                            .font(self.theme.typography.title)
                            .foregroundStyle(self.theme.palette.primaryText)
                            .multilineTextAlignment(.center)
                        Text(AppLocalization.text("Set up your voice so matching speech is labelled You in future recordings. The voice profile stays on this device."))
                            .font(self.theme.typography.body)
                            .foregroundStyle(self.theme.palette.secondaryText)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                        MeetingOwnerVoiceSettingsContent(model: self.ownerVoice, microphone: nil, layout: .setup)
                            .fluidOnboardingStepCard()
                            .frame(maxWidth: 560, alignment: .leading)
                        if self.ownerVoiceStartTask != nil {
                            ProgressView(AppLocalization.text("Preparing microphone…"))
                        }
                        if self.ownerVoiceSpeechRestoreTask != nil {
                            ProgressView(AppLocalization.text("Loading..."))
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, self.theme.metrics.spacing.xxl)
                    .padding(.vertical, self.theme.metrics.spacing.xl)
                }
                self.ownerVoiceFooter
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .accessibilityIdentifier("onboarding.owner-voice")
    }

    @ViewBuilder private var ownerVoiceFooter: some View {
        if !self.isOwnerVoiceBusy {
            let sampleIsReady = self.ownerVoice.phase == .ready
            let speechNeedsRetry = self.ownerVoiceSpeechModelToRestore != nil && !self.asr.isAsrReady
            self.cinematicFooter(
                continueTitle: speechNeedsRetry ? "Try again" : sampleIsReady ? "Save" : self.ownerVoice.hasProfile ? "Continue" : "Record",
                canContinue: true,
                continueAction: self.forThisStep {
                    if speechNeedsRetry { self.restoreSpeechAfterOwnerVoiceIfNeeded() }
                    else if sampleIsReady { self.ownerVoice.save() }
                    else if self.ownerVoice.hasProfile { self.goNext(outcome: .completed) }
                    else { self.startOwnerVoiceEnrollment() }
                },
                skipTitle: sampleIsReady || self.ownerVoice.hasProfile ? "Record again" : "Not now",
                canSkip: true,
                skipAction: self.forThisStep {
                    if sampleIsReady || self.ownerVoice.hasProfile { self.startOwnerVoiceEnrollment() }
                    else { self.goNext(outcome: .skipped) }
                }
            )
        } else {
            HStack {
                self.cinematicFooterButton(title: "Cancel", kind: .back, isEnabled: true) {
                    self.cancelOwnerVoiceEnrollment()
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("ownerVoice.cancel")
                Spacer()
                if self.ownerVoice.phase == .recording {
                    let longEnough = self.ownerVoice.seconds >= MeetingOwnerVoiceEnrollmentCapture.recommendedSeconds
                    self.cinematicFooterButton(title: longEnough ? "Done" : "Stop", kind: longEnough ? .next : .skip, isEnabled: true) {
                        self.ownerVoice.finishRecording()
                    }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("ownerVoice.stop")
                }
            }
            .padding(.horizontal, FluidOnboardingLayout.footerHorizontalInset)
            .padding(.bottom, FluidOnboardingLayout.footerBottomInset)
        }
    }

    var meetingLocationStep: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                Color.clear.frame(height: FluidOnboardingLayout.progressReservedHeight)

                OnboardingFittedContent(width: 760) {
                    VStack(spacing: self.theme.metrics.spacing.lg) {
                        FluidOnboardingCompactAppIconMark()
                            .padding(.bottom, self.theme.metrics.spacing.sm)

                        Text(AppLocalization.text("Meeting location"))
                            .font(self.theme.typography.title)
                            .foregroundStyle(self.theme.palette.primaryText)
                            .multilineTextAlignment(.center)

                        Text(AppLocalization.text("Optional: Add the meeting address using your location."))
                            .font(self.theme.typography.body)
                            .foregroundStyle(self.theme.palette.secondaryText)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)

                        MeetingLocationSettingsContent()
                            .frame(maxWidth: 560, alignment: .leading)
                            .padding(self.theme.metrics.spacing.lg)
                            .background(
                                self.theme.palette.cardBackground,
                                in: RoundedRectangle(cornerRadius: self.theme.metrics.corners.lg)
                            )
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, self.theme.metrics.spacing.xxl)
                    .padding(.vertical, self.theme.metrics.spacing.xl)
                }

                self.cinematicFooter(
                    continueTitle: self.primaryButtonTitle,
                    canContinue: self.canContinue,
                    continueAction: self.handlePrimaryAction,
                    skipTitle: "Not now",
                    canSkip: true,
                    skipAction: {
                        self.appServices.meetingLocation.setEnabled(false)
                        self.finishLocationStep(outcome: .skipped)
                    }
                )
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .accessibilityIdentifier("onboarding.meeting-location")
    }

    var accountStep: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                Color.clear.frame(height: FluidOnboardingLayout.progressReservedHeight)
                OnboardingFittedContent(width: 760) {
                    VStack(spacing: self.theme.metrics.spacing.lg) {
                        FluidOnboardingCompactAppIconMark()
                        Text(AppLocalization.text("account.onboarding.title", defaultValue: "Optional account"))
                            .font(self.theme.typography.title)
                            .foregroundStyle(self.theme.palette.primaryText)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                        DesktopAccountView(account: self.accountSession, publication: self.appServices.cloudPublication,
                                           signOut: self.appServices.logout,
                                           onActivityChanged: { self.isAccountActionInProgress = $0 })
                            .disabled(self.isLeavingAccountAsGuest)
                            .padding(self.theme.metrics.spacing.lg)
                            .background(self.theme.palette.cardBackground, in: RoundedRectangle(cornerRadius: self.theme.metrics.corners.lg))
                            .frame(maxWidth: 560)
                    }
                    .padding(.horizontal, self.theme.metrics.spacing.xxl)
                    .padding(.vertical, self.theme.metrics.spacing.xl)
                }
                self.cinematicFooter(
                    continueTitle: self.primaryButtonTitle,
                    canContinue: self.canContinue,
                    continueAction: self.handlePrimaryAction
                )
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .accessibilityIdentifier("onboarding.account")
    }


    var orderedOnboardingInputDevices: [AudioDevice.Device] {
        let devicesByUID = Dictionary(
            self.onboardingInputDevices.map { ($0.uid, $0) },
            uniquingKeysWith: { current, _ in current }
        )
        var ordered = self.settings.microphonePriority.compactMap { devicesByUID[$0.uid] }
        let knownUIDs = Set(ordered.map(\.uid))
        ordered.append(contentsOf: self.onboardingInputDevices.filter { !knownUIDs.contains($0.uid) })
        return ordered
    }

    func isOnboardingRouteSelected(_ route: VoiceEngineLanguageRoute) -> Bool {
        self.selectedOnboardingRoute?.id == route.id || self.isRouteSelectedInSettings(route)
    }

    func isRouteSelectedInSettings(_ route: VoiceEngineLanguageRoute) -> Bool {
        guard route.model == self.settings.selectedSpeechModel else {
            return false
        }

        switch route.binding {
        case .automatic, .whisper:
            return self.settings.onboardingSelectedLanguageID == route.language.id
        case let .appleSpeech(localeIdentifier):
            return self.settings.selectedAppleSpeechLocaleIdentifier == localeIdentifier
        case let .cohere(language):
            return self.settings.selectedCohereLanguage == language
        case let .cohereV2(language):
            return self.settings.selectedCohereV2Language == language
        case let .nemotron(language):
            return self.settings.selectedNemotronLanguage == language
        }
    }

    func refreshOnboardingMicrophoneAuthorization(checkModels: Bool = false) {
        Task { @MainActor in
            await AudioStartupGate.shared.scheduleOpenAfterInitialUISettled()
            await AudioStartupGate.shared.waitUntilOpen()
            guard self.isOnboardingFlowVisible else { return }

            self.asr.micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
            if self.step == .permissions, self.isMicrophoneReady {
                self.refreshOnboardingMicrophones(startPreview: true)
            }
            if checkModels {
                await self.asr.checkIfModelsExistAsync()
            }
        }
    }

    func refreshOnboardingMicrophones(startPreview: Bool) {
        guard self.isOnboardingFlowVisible else { return }
        self.onboardingMicrophoneRefreshGeneration &+= 1
        let generation = self.onboardingMicrophoneRefreshGeneration
        let suppressedUIDs = self.settings.suppressedMicrophoneUIDs

        Task { @MainActor in
            await AudioStartupGate.shared.scheduleOpenAfterInitialUISettled()
            await AudioStartupGate.shared.waitUntilOpen()
            guard generation == self.onboardingMicrophoneRefreshGeneration,
                  self.isOnboardingFlowVisible,
                  self.step == .permissions,
                  self.isMicrophoneReady
            else { return }

            DispatchQueue.global(qos: .userInitiated).async {
                let inputs = AudioDevice.listInputDevicesRefreshingLiveness()
                let defaultInputUID = AudioDevice.getDefaultInputDevice()?.uid
                let usableInputs = inputs.filter { device in
                    suppressedUIDs.contains(device.uid) == false && AudioDevice.isInputDeviceUsable(device)
                }

                DispatchQueue.main.async {
                    guard generation == self.onboardingMicrophoneRefreshGeneration,
                          self.isOnboardingFlowVisible,
                          self.step == .permissions,
                          self.isMicrophoneReady
                    else { return }

                    let selectedInput = self.appServices.microphonePreferenceCoordinator
                        .reconcileMicrophoneSelection(
                            availableInputs: inputs,
                            defaultInputUID: defaultInputUID
                        )
                    self.onboardingInputDevices = usableInputs
                    self.selectedOnboardingInputUID = selectedInput?.uid ?? usableInputs.first?.uid ?? ""

                    if startPreview {
                        self.startOnboardingMicrophonePreviewIfNeeded()
                    }
                }
            }
        }
    }

    func selectOnboardingMicrophone(uid: String) {
        guard let device = self.onboardingInputDevices.first(where: { $0.uid == uid }) else {
            return
        }

        self.settings.recordInputDeviceSelection(device.uid, name: device.name)
        self.selectedOnboardingInputUID = device.uid
        self.onboardingMicrophoneLevel = 0
        self.lastOnboardingMicrophoneLevelUpdate = 0
        self.startOnboardingMicrophonePreviewIfNeeded(forceRestart: true)
    }

    func startOnboardingMicrophonePreviewIfNeeded(forceRestart: Bool = false) {
        guard self.step == .permissions,
              self.isOnboardingFlowVisible,
              self.isMicrophoneReady,
              self.selectedOnboardingInputUID.isEmpty == false
        else { return }
        if forceRestart == false,
           self.previewedOnboardingInputUID == self.selectedOnboardingInputUID,
           self.asr.isMicrophonePreviewActive || self.microphonePreviewTask != nil
        {
            return
        }

        let selectedUID = self.selectedOnboardingInputUID
        self.microphonePreviewGeneration &+= 1
        let generation = self.microphonePreviewGeneration
        self.microphonePreviewTask?.cancel()
        self.previewedOnboardingInputUID = selectedUID
        self.microphonePreviewTask = Task { @MainActor in
            await self.asr.stopMicrophonePreview(retainPreparedCapture: false)
            guard generation == self.microphonePreviewGeneration,
                  Task.isCancelled == false,
                  self.step == .permissions,
                  self.isMicrophoneReady,
                  self.selectedOnboardingInputUID == selectedUID
            else {
                if generation == self.microphonePreviewGeneration {
                    self.microphonePreviewTask = nil
                }
                return
            }

            await self.asr.startMicrophonePreview()
            guard generation == self.microphonePreviewGeneration,
                  Task.isCancelled == false,
                  self.step == .permissions,
                  self.selectedOnboardingInputUID == selectedUID
            else {
                if generation == self.microphonePreviewGeneration {
                    await self.asr.stopMicrophonePreview()
                    self.microphonePreviewTask = nil
                }
                return
            }
            if self.asr.isMicrophonePreviewActive == false {
                self.previewedOnboardingInputUID = nil
            }
            self.microphonePreviewTask = nil
        }
    }

    func stopOnboardingMicrophonePreview() {
        self.microphonePreviewGeneration &+= 1
        let generation = self.microphonePreviewGeneration
        self.microphonePreviewTask?.cancel()
        self.microphonePreviewTask = Task { @MainActor in
            await self.asr.stopMicrophonePreview()
            guard generation == self.microphonePreviewGeneration else { return }
            self.onboardingMicrophoneLevel = 0
            self.lastOnboardingMicrophoneLevelUpdate = 0
            self.previewedOnboardingInputUID = nil
            self.microphonePreviewTask = nil
        }
    }

    func suspendOnboardingMicrophonePreviewForDictation() {
        self.microphonePreviewGeneration &+= 1
        self.microphonePreviewTask?.cancel()
        self.microphonePreviewTask = nil
        self.onboardingMicrophoneLevel = 0
        self.lastOnboardingMicrophoneLevelUpdate = 0
        self.previewedOnboardingInputUID = nil
    }
}

private struct OnboardingMicrophoneSetupPanel: View {
    @Environment(\.theme) private var theme
    let devices: [AudioDevice.Device]
    let selectedUID: String
    let level: CGFloat
    let errorMessage: String?
    let onSelect: (String) -> Void

    private var status: (text: String, color: Color) {
        if let errorMessage, errorMessage.isEmpty == false {
            return ("Microphone unavailable", self.theme.palette.readableText(self.theme.palette.warning))
        }
        return ("Input level", self.theme.palette.secondaryText)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let activeBarCount = min(16, max(0, Int(ceil(self.level * 16))))

        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Text("Select your microphone")
                    .font(.fluidSystem(size: 12, weight: .semibold))
                    .foregroundStyle(self.theme.palette.secondaryText)

                Spacer(minLength: 12)

                if self.devices.isEmpty {
                    Text("No microphone available")
                        .font(.fluidSystem(size: 12, weight: .semibold))
                        .foregroundStyle(self.theme.palette.readableText(self.theme.palette.warning))
                } else {
                    FluidDropdownPicker(
                        "Input microphone",
                        selectedTitle: self.devices.first(where: { $0.uid == self.selectedUID })?.name ?? AppLocalization.text("Choose microphone"),
                        selection: Binding(
                            get: { self.selectedUID },
                            set: self.onSelect
                        )
                    ) {
                        ForEach(self.devices) { device in
                            Text(device.name).tag(device.uid)
                        }
                    }
                    .labelsHidden()
                    .fluidDropdownStyle()
                    .frame(width: 248)
                    .tint(.white)
                    .accessibilityLabel(Text("Input microphone"))
                    .accessibilityHint(AppBrand.text("Moves the selected microphone to first in FluidVoice priority"))
                }
            }
            .padding(.horizontal, 18)
            .frame(height: 62)

            Rectangle()
                .fill(self.theme.palette.primaryText.opacity(0.08))
                .frame(height: 1)
                .padding(.horizontal, 18)

            HStack(spacing: 12) {
                Circle()
                    .fill(self.status.color)
                    .frame(width: 6, height: 6)

                Text(AppLocalization.text(self.status.text))
                    .font(.fluidSystem(size: 11, weight: .semibold))
                    .foregroundStyle(self.status.color)

                Spacer()

                HStack(spacing: 0) {
                    ForEach(0..<16, id: \.self) { index in
                        Capsule()
                            .fill(
                                index < activeBarCount
                                    ? self.theme.palette.accent.opacity(0.92)
                                    : self.theme.palette.primaryText.opacity(0.14)
                            )
                            .frame(width: 5, height: 15)

                        if index < 15 {
                            Spacer(minLength: 0)
                        }
                    }
                }
                .frame(width: 248)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Microphone input level")
                .accessibilityValue("\(Int((self.level * 100).rounded())) percent")
            }
            .padding(.horizontal, 18)
            .frame(height: 50)
        }
        .background(
            shape
                .fill(self.theme.palette.primaryText.opacity(0.040))
                .overlay(shape.stroke(self.theme.palette.primaryText.opacity(0.10), lineWidth: 1))
        )
    }
}
