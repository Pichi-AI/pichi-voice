import AppKit
import Combine
import Foundation

@MainActor
final class AutomaticDictionaryTrainingSession: ObservableObject {
    enum Screen: Equatable {
        case choice
        case options
        case training
        case success
    }

    enum CapturePhase: Equatable {
        case idle
        case starting
        case recording
        case processing
    }

    let candidate: AutomaticDictionaryCorrectionCandidate

    @Published private(set) var screen: Screen = .choice
    @Published private(set) var capturePhase: CapturePhase = .idle
    @Published private(set) var variants: [String]
    @Published private(set) var sampleCount = 0
    @Published private(set) var lastOutput = ""
    @Published private(set) var lastOutputIsCovered = false
    @Published private(set) var consecutiveCoveredCaptures = 0
    @Published private(set) var statusMessage = ""
    @Published private(set) var hasError = false
    @Published private(set) var successTitle = "Added to Dictionary"
    @Published private(set) var archiveWarning: String?
    @Published private(set) var isAutomaticCaptureEnabled = false
    @Published private(set) var isUndoingSavedCorrection = false
    @Published private(set) var didUndoSavedCorrection = false

    @Published var repeatFailed = false
    /// Other places of this word were changed in the text.
    @Published var hasRepeats = false
    @Published private(set) var isSaveUndone = false
    @Published private(set) var isUndoExpired = false
    @Published private(set) var isUndoIncomplete = false
    /// Answers whether every changed place is back.
    var onUndoRepeats: ((@escaping (Bool) -> Void) -> Void)?
    /// Nothing of the dictionary is left to undo, only the places in the text.
    var undoesOnlyRepeats: Bool { self.isSaveUndone || self.savedCorrection?.wasAlreadyPresent == true }
    var canUndo: Bool { !self.isUndoExpired && !self.didUndoSavedCorrection && (!self.undoesOnlyRepeats || self.hasRepeats) }
    @Published private(set) var savedCorrection: DictionaryAudioLearningService.SavedCorrection?
    var isSavedCorrection: Bool { self.savedCorrection != nil }

    var onInteraction: (() -> Void)?
    var onSuccess: (() -> Void)?
    var onOpenDictionary: (() -> Void)?

    private let profile = PrivateProfileStorage.current
    private var privateCapture: PrivateDirectDictationCapture?
    private var isProfileVisible: Bool { PrivateProfileStorage.isReadable(profile) && PrivateProfileStorage.acceptsNewWork }
    private let asr: ASRService
    private let audioLearning: DictionaryAudioLearningService
    private let archiveExample: (@Sendable (DictionaryCorrectionExample) async throws -> Void)?
    private let archiveSaves: DictionaryCorrectionArchiveSaveCoordinator
    private var stopRequestedDuringStart = false
    private var trainedSpellings = Set<String>()
    private var didStartAudioCapture = false
    private var discardCurrentCapture = false
    private var isCancelled = false
    private var stopTask: Task<Void, Never>?
    private var trainingGeneration: String?
    private var activeCaptureToken: Int?
    private var pronunciationSettingsObserver: AnyCancellable?
    private var undoTask: Task<Void, Never>?

    private var trainingRunIsCurrent: Bool {
        !self.isProfileVisible ? self.trainingGeneration != nil :
            DictionaryMatcherExperiment.sharedFeaturesEnabled && self.trainingGeneration == DictionaryMatcherExperiment.generation
    }

    init(
        candidate: AutomaticDictionaryCorrectionCandidate,
        asr: ASRService,
        audioLearning: DictionaryAudioLearningService? = nil,
        savedCorrection: DictionaryAudioLearningService.SavedCorrection? = nil,
        archiveExample: (@Sendable (DictionaryCorrectionExample) async throws -> Void)? = nil,
        archiveSaves: DictionaryCorrectionArchiveSaveCoordinator? = nil
    ) {
        self.candidate = candidate
        self.asr = asr
        self.audioLearning = audioLearning ?? .shared
        self.savedCorrection = savedCorrection
        self.archiveExample = archiveExample
        self.archiveSaves = archiveSaves ?? .shared

        let replacement = CustomDictionaryTrainingMerge.normalizedReplacement(candidate.correctedText)
        let savedVariants = self.audioLearning.dictionaryEntries
            .filter { $0.replacement.caseInsensitiveCompare(replacement) == .orderedSame }
            .flatMap(\.triggers)
        self.variants = CustomDictionaryTrainingMerge.normalizedTriggers(
            from: savedVariants + [candidate.heardText],
            intendedReplacement: replacement
        )
        if savedCorrection != nil {
            self.screen = .success
            self.successTitle = savedCorrection?.wasAlreadyPresent == true ? "Already in Dictionary" : "Saved to Dictionary"
        }
        // Observe the generation too: SwiftUI may coalesce a rapid OFF then ON.
        self.pronunciationSettingsObserver = NotificationCenter.default.publisher(for: DictionaryMatcherExperiment.didChangeNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isProfileVisible, self.trainingGeneration != nil, !self.trainingRunIsCurrent else { return }
                    self.disablePronunciationTraining()
                }
            }
    }

    var intendedText: String {
        CustomDictionaryTrainingMerge.normalizedReplacement(self.candidate.correctedText)
    }

    func updateSavedCorrection(_ receipt: DictionaryAudioLearningService.SavedCorrection) {
        guard receipt.id == self.savedCorrection?.id, !self.isCancelled, !self.isUndoingSavedCorrection,
              !self.didUndoSavedCorrection, !self.isUndoExpired, receipt.isCurrent else { return }
        self.savedCorrection = receipt
        self.successTitle = receipt.wasAlreadyPresent ? "Already in Dictionary" : "Saved to Dictionary"
    }

    func undoSavedCorrection() {
        guard let receipt = self.savedCorrection, receipt.isCurrent, self.isProfileVisible,
              !self.isCancelled, !self.isUndoingSavedCorrection, !self.didUndoSavedCorrection, !self.isUndoExpired else { return }
        self.onInteraction?()
        self.isUndoingSavedCorrection = true
        self.isUndoIncomplete = false
        self.hasError = false
        self.statusMessage = ""
        if self.undoesOnlyRepeats {
            // This acknowledgement owns no existing sample or dictionary rule.
            self.audioLearning.discardPendingEvidence(receipt.id)
            self.undoRepeats(of: receipt)
            return
        }
        self.undoTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.undoTask = nil }
            do {
                let outcome = try await self.audioLearning.undoOutcome(receipt)
                guard !Task.isCancelled, !self.isCancelled, self.isProfileVisible,
                      self.savedCorrection?.id == receipt.id else { return }
                if outcome == .expired {
                    self.isUndoingSavedCorrection = false
                    self.isUndoExpired = true
                    self.successTitle = "Undo expired. Open the dictionary to edit this word."
                    return
                }
                self.isSaveUndone = true
                self.successTitle = outcome == .undone ? "Save undone" : "Save already removed"
                self.undoRepeats(of: receipt)
            } catch {
                guard !Task.isCancelled, !self.isCancelled, self.isProfileVisible,
                      self.savedCorrection?.id == receipt.id else { return }
                self.isUndoingSavedCorrection = false
                self.hasError = true
                self.statusMessage = "Couldn't undo this save. Try again."
            }
        }
    }

    private func undoRepeats(of receipt: DictionaryAudioLearningService.SavedCorrection) {
        let finish: (Bool) -> Void = { [weak self] isComplete in
            guard let self, !self.isCancelled, self.isProfileVisible, self.savedCorrection?.id == receipt.id else { return }
            self.isUndoingSavedCorrection = false
            self.isUndoIncomplete = !isComplete
            self.didUndoSavedCorrection = isComplete
            if isComplete, receipt.wasAlreadyPresent { self.successTitle = "Replacements undone" }
            self.onSuccess?()
        }
        guard let onUndoRepeats = self.onUndoRepeats else { return finish(true) }
        onUndoRepeats(finish)
    }

    func openSavedDictionary() {
        guard let receipt = self.savedCorrection, receipt.isCurrent, self.isProfileVisible,
              !self.isCancelled, !self.isUndoingSavedCorrection else { return }
        self.onInteraction?()
        NotificationCenter.default.post(name: .openCustomDictionaryFromVoiceEngine, object: receipt.entry.id)
        self.onOpenDictionary?()
    }

    /// Conceal private notice data synchronously; the shared worker owns any
    /// already-admitted undo and its joined profile retirement.
    func concealSavedCorrection() {
        guard self.isSavedCorrection else { return }
        self.savedCorrection = nil
        self.isCancelled = true
        self.undoTask?.cancel()
    }

    var readinessProgress: Int {
        guard self.lastOutputIsCovered else { return 0 }
        return min(self.consecutiveCoveredCaptures, CustomDictionaryTrainingMerge.readyCoveredCount)
    }

    var isReady: Bool {
        self.readinessProgress >= CustomDictionaryTrainingMerge.readyCoveredCount
    }

    var finalOutputText: String {
        guard !self.lastOutput.isEmpty else { return "Record to check" }
        return self.lastOutputIsCovered ? self.intendedText : self.lastOutput
    }

    var canSave: Bool {
        DictionaryMatcherExperiment.sharedFeaturesEnabled && self.isReady && !self.variants.isEmpty && self.capturePhase == .idle
    }

    var canUseRecordButton: Bool {
        guard DictionaryMatcherExperiment.sharedFeaturesEnabled else { return false }
        if self.isAutomaticCaptureEnabled {
            return true
        }
        switch self.capturePhase {
        case .starting, .recording, .processing:
            return false
        case .idle:
            return !self.asr.isRunning && (
                self.sampleCount < CustomDictionaryTrainingMerge.maxSamples || !self.isReady
            )
        }
    }

    var recordButtonIsStop: Bool {
        self.isAutomaticCaptureEnabled || self.capturePhase == .starting || self.capturePhase == .recording
    }

    var recordButtonTitle: String {
        if self.isAutomaticCaptureEnabled {
            return "Stop"
        }
        switch self.capturePhase {
        case .starting:
            return self.stopRequestedDuringStart ? "Stopping..." : "Stop"
        case .recording:
            return "Stop"
        case .processing:
            return "Checking..."
        case .idle:
            return self.sampleCount >= CustomDictionaryTrainingMerge.maxSamples && !self.isReady
                ? "Try Again"
                : "Start"
        }
    }

    func beginTraining() {
        guard self.isProfileVisible, DictionaryMatcherExperiment.sharedFeaturesEnabled, !self.isCancelled, self.screen == .choice, self.capturePhase == .idle else { return }
        self.onInteraction?()
        self.screen = .training
        self.statusMessage = ""
        self.hasError = false
        let generation = DictionaryMatcherExperiment.generation
        Task {
            guard self.isProfileVisible, DictionaryMatcherExperiment.sharedFeaturesEnabled, generation == DictionaryMatcherExperiment.generation, !self.isCancelled else { return }
            await DictionaryTrainingEndpointMonitor.shared.prepare()
        }
    }

    /// The full dictionary wizard owns all new pronunciation recordings.
    func continueInDictionary() {
        guard self.isProfileVisible, !self.isCancelled, self.capturePhase == .idle,
              self.candidate.negativeCorrection == nil,
              let request = DictionaryWordTrainingRequest(candidate: self.candidate, profile: self.profile) else { return }
        self.onInteraction?()
        NotificationCenter.default.post(name: .openDictionaryWordTraining, object: request)
        self.onOpenDictionary?()
    }

    func showOptions() {
        guard self.isProfileVisible, !self.isCancelled, self.screen == .choice, self.capturePhase == .idle else { return }
        self.onInteraction?()
        self.statusMessage = ""
        self.hasError = false
        self.screen = .options
    }

    func returnToChoice() {
        guard self.screen == .training || self.screen == .options, self.capturePhase == .idle else { return }
        self.onInteraction?()
        self.isAutomaticCaptureEnabled = false
        self.screen = .choice
    }

    func toggleCapture() {
        guard self.isProfileVisible else { return }
        guard DictionaryMatcherExperiment.sharedFeaturesEnabled else {
            self.disablePronunciationTraining()
            return
        }
        self.onInteraction?()
        if self.isAutomaticCaptureEnabled {
            self.isAutomaticCaptureEnabled = false
            switch self.capturePhase {
            case .starting, .recording:
                Task { await self.stopCapture() }
            case .idle, .processing:
                break
            }
        } else if self.capturePhase == .idle {
            if self.sampleCount >= CustomDictionaryTrainingMerge.maxSamples, !self.isReady {
                self.resetVerificationAttempts()
            }
            self.trainingGeneration = DictionaryMatcherExperiment.generation
            self.isAutomaticCaptureEnabled = true
            Task { await self.startCapture() }
        }
    }

    func addOnlyCorrection() {
        guard self.candidate.negativeCorrection == nil, self.isProfileVisible, !self.isCancelled, self.capturePhase == .idle else { return }
        self.persist(triggers: [self.candidate.heardText], confirmed: [self.candidate.heardText])
    }

    func confirmWrongMatch() {
        guard self.isProfileVisible, DictionaryMatcherExperiment.collectNegatives, !self.isCancelled, self.capturePhase == .idle,
              let correction = self.candidate.negativeCorrection else { return }
        self.onInteraction?()
        self.capturePhase = .processing
        self.statusMessage = "Saving wrong match…"
        let pronunciationGeneration = DictionaryMatcherExperiment.generation
        let store = DictionaryNegativeExampleStore.shared
        let pronunciationStore = PronunciationDictionaryStore.shared
        Task { @MainActor in
            defer { self.capturePhase = .idle }
            guard self.isProfileVisible, DictionaryMatcherExperiment.collectNegatives, pronunciationGeneration == DictionaryMatcherExperiment.generation else { return }
            let revision = await store.revision()
            let evidence = correction.evidence
            func entryIsCurrent() -> Bool {
                SettingsStore.shared.customDictionaryEntries.contains { $0.id == evidence.entryID && $0.replacement == evidence.label }
            }
            do {
                let profiles = await pronunciationStore.allProfiles()
                guard self.isProfileVisible, !self.isCancelled, DictionaryMatcherExperiment.collectNegatives,
                      pronunciationGeneration == DictionaryMatcherExperiment.generation, entryIsCurrent(),
                      correction.expiresAt > Date(), DictionaryRejectionService.matchesSourceProfile(evidence, in: profiles) else { throw PronunciationDictionaryStoreError.staleEvidence }
                try await store.save(correction, expectedRevision: revision)
                let latest = await pronunciationStore.allProfiles()
                let latestRevision = await store.revision()
                guard self.isProfileVisible, !self.isCancelled, DictionaryMatcherExperiment.collectNegatives,
                      pronunciationGeneration == DictionaryMatcherExperiment.generation, entryIsCurrent(),
                      latestRevision == revision,
                      DictionaryRejectionService.matchesSourceProfile(evidence, in: latest)
                else {
                    try await store.remove(id: evidence.id)
                    throw PronunciationDictionaryStoreError.staleEvidence
                }
                self.completeSave(title: "Wrong Match Saved")
            } catch {
                guard self.isProfileVisible, !self.isCancelled else { return }
                self.hasError = true
                self.statusMessage = "Couldn’t save this example. It may have expired or the word changed."
            }
        }
    }

    func addTrainedReplacement() {
        guard self.isProfileVisible, self.canSave, !self.isCancelled else { return }
        self.isAutomaticCaptureEnabled = false
        self.capturePhase = .processing
        let variants = self.variants
        let pronunciationGeneration = DictionaryMatcherExperiment.generation
        Task { @MainActor in
            guard self.isProfileVisible, DictionaryMatcherExperiment.sharedFeaturesEnabled, pronunciationGeneration == DictionaryMatcherExperiment.generation else {
                self.capturePhase = .idle
                return
            }
            let filtered = await VoiceTrainingAliasFilter.filter(variants)
            self.capturePhase = .idle
            guard self.isProfileVisible, DictionaryMatcherExperiment.sharedFeaturesEnabled,
                  pronunciationGeneration == DictionaryMatcherExperiment.generation, !self.isCancelled else { return }
            guard !filtered.accepted.isEmpty else {
                self.hasError = true
                self.statusMessage = filtered.rejectionMessage
                return
            }
            let confirmed = self.trainedSpellings.union([self.candidate.heardText.lowercased()])
            self.persist(triggers: filtered.accepted, confirmed: filtered.accepted.filter { confirmed.contains($0) })
        }
    }

    func removeVariant(_ variant: String) {
        guard self.capturePhase == .idle else { return }
        self.onInteraction?()
        self.variants.removeAll { $0.caseInsensitiveCompare(variant) == .orderedSame }
        self.refreshCoverageAfterVariantRemoval()
    }

    private var ownsTrainingEndpoint: Bool {
        self.activeCaptureToken.map { self.asr.dictionaryCaptureToken == $0 } ?? false
    }

    func cancel() {
        self.isCancelled = true
        self.undoTask?.cancel()
        guard !self.isSavedCorrection else { return }
        self.trainingGeneration = nil
        self.discardCurrentCapture = true
        self.isAutomaticCaptureEnabled = false
        if self.ownsTrainingEndpoint { DictionaryTrainingEndpointMonitor.shared.stop() }
        switch self.capturePhase {
        case .starting:
            self.stopRequestedDuringStart = true
            Task { await self.asr.cancelPendingPronunciationTrainingStart() }
        case .recording:
            self.stopTask?.cancel()
            self.stopTask = Task { await self.finishCapture() }
        case .idle, .processing:
            break
        }
    }

    func disablePronunciationTraining() {
        guard !self.isSavedCorrection else { return }
        self.trainingGeneration = nil
        self.discardCurrentCapture = true
        self.isAutomaticCaptureEnabled = false
        if self.ownsTrainingEndpoint { DictionaryTrainingEndpointMonitor.shared.stop() }
        if self.capturePhase == .starting {
            self.stopRequestedDuringStart = true
            Task { await self.asr.cancelPendingPronunciationTrainingStart() }
        } else if self.capturePhase == .recording {
            self.stopTask?.cancel()
            self.stopTask = Task { await self.finishCapture() }
        }
        if self.screen == .training { self.screen = .choice }
    }

    private func startCapture() async {
        guard self.isProfileVisible, self.trainingRunIsCurrent, !self.isCancelled, self.isAutomaticCaptureEnabled,
              self.capturePhase == .idle,
              !self.asr.isRunning,
              self.sampleCount < CustomDictionaryTrainingMerge.maxSamples
        else {
            self.isAutomaticCaptureEnabled = false
            return
        }

        let settings = SettingsStore.shared
        guard let capture = try? PrivateDirectDictationCapture(asr: self.asr,
            savesHistory: settings.saveTranscriptionHistory,
            savesAudio: settings.saveAudioWithTranscriptionHistory,
            transcriptionModel: settings.selectedSpeechModel.displayName,
            forDictionaryTraining: true) else { return }
        self.privateCapture = capture
        let generation = self.trainingGeneration
        self.activeCaptureToken = nil
        self.stopRequestedDuringStart = false
        self.didStartAudioCapture = false
        self.discardCurrentCapture = false
        self.capturePhase = .starting
        self.hasError = false
        self.statusMessage = "Starting..."

        await capture.start { [weak self] in
            guard let self else { return }
            self.activeCaptureToken = self.asr.dictionaryCaptureToken
            self.didStartAudioCapture = true
            self.capturePhase = .recording
            if self.stopRequestedDuringStart || self.isCancelled || !self.trainingRunIsCurrent || self.trainingGeneration != generation {
                self.statusMessage = "Stopping..."
                self.stopTask?.cancel()
                self.stopTask = Task { await self.finishCapture() }
            } else {
                self.statusMessage = "Listening..."
            }
        }
        guard !capture.isFinished, self.didStartAudioCapture, self.asr.isRunning, self.asr.dictionaryCaptureToken == self.activeCaptureToken else {
            self.capturePhase = .idle
            self.stopRequestedDuringStart = false
            self.isAutomaticCaptureEnabled = false
            guard !self.didStartAudioCapture else { return }
            guard !self.isCancelled, self.trainingRunIsCurrent else { return }
            self.hasError = true
            self.statusMessage = "Couldn't start recording. Check microphone access and try again."
            return
        }

        if self.stopRequestedDuringStart || self.isCancelled || !self.trainingRunIsCurrent || self.trainingGeneration != generation {
            await self.finishCapture()
            return
        }

        if self.capturePhase == .starting {
            self.capturePhase = .recording
            self.statusMessage = "Listening..."
        }
        DictionaryTrainingEndpointMonitor.shared.start(asr: self.asr) { [weak self] in
            self?.handleAutomaticSpeechEnd()
        }
    }

    private func stopCapture() async {
        DictionaryTrainingEndpointMonitor.shared.stop()
        switch self.capturePhase {
        case .starting:
            self.stopRequestedDuringStart = true
            self.statusMessage = "Stopping..."
        case .recording:
            await self.finishCapture()
        case .idle, .processing:
            break
        }
    }

    private func handleAutomaticSpeechEnd() {
        guard self.trainingRunIsCurrent, !self.isCancelled, self.isAutomaticCaptureEnabled,
              self.capturePhase == .starting || self.capturePhase == .recording
        else {
            return
        }
        self.statusMessage = "Stopping..."
        self.stopTask?.cancel()
        self.stopTask = Task { await self.stopCapture() }
    }

    private func finishCapture() async {
        guard self.capturePhase == .recording || self.capturePhase == .starting else { return }
        DictionaryTrainingEndpointMonitor.shared.stop()
        self.capturePhase = .processing
        self.stopRequestedDuringStart = false
        self.hasError = false
        self.statusMessage = "Checking..."

        // A settings change may already have stopped this capture. Never stop normal dictation.
        guard let captureToken = self.activeCaptureToken, self.asr.dictionaryCaptureToken == captureToken else {
            self.capturePhase = .idle
            self.isAutomaticCaptureEnabled = false
            self.discardCurrentCapture = false
            return
        }
        let generation = self.trainingGeneration
        guard let capture = self.privateCapture else { return }
        let transcript = await capture.stop()
        self.activeCaptureToken = nil
        let shouldDiscard = !capture.isVisible || self.discardCurrentCapture || self.isCancelled || !self.trainingRunIsCurrent || self.trainingGeneration != generation
        if shouldDiscard { self.isAutomaticCaptureEnabled = false }
        self.capturePhase = .idle
        self.discardCurrentCapture = false
        if !shouldDiscard { self.addTrainingVariant(from: transcript) }
        capture.acknowledgeVisibleResult()
        await capture.complete()
        if self.privateCapture?.output.id == capture.output.id { self.privateCapture = nil }
        guard !shouldDiscard else { return }
        await self.continueAutomaticCaptureIfNeeded()
    }

    private func continueAutomaticCaptureIfNeeded() async {
        guard self.isProfileVisible, self.trainingRunIsCurrent, !self.isCancelled, self.isAutomaticCaptureEnabled,
              !self.isReady,
              self.sampleCount < CustomDictionaryTrainingMerge.maxSamples
        else {
            self.isAutomaticCaptureEnabled = false
            return
        }

        await Task.yield()
        await self.startCapture()
    }

    private func resetVerificationAttempts() {
        self.trainedSpellings.removeAll()
        self.sampleCount = 0
        self.lastOutput = ""
        self.lastOutputIsCovered = false
        self.consecutiveCoveredCaptures = 0
        self.statusMessage = ""
        self.hasError = false
    }

    private func addTrainingVariant(from transcript: String) {
        guard let detected = CustomDictionaryTrainingMerge.normalizedTrigger(transcript) else {
            self.lastOutput = ""
            self.lastOutputIsCovered = false
            self.consecutiveCoveredCaptures = 0
            self.hasError = true
            self.statusMessage = "Nothing heard. Try again."
            return
        }

        self.trainedSpellings.insert(detected)
        self.lastOutput = detected
        self.sampleCount = min(self.sampleCount + 1, CustomDictionaryTrainingMerge.maxSamples)

        let matchesReplacement = detected.caseInsensitiveCompare(self.intendedText) == .orderedSame
        let isCaptured = self.variants.contains { $0.caseInsensitiveCompare(detected) == .orderedSame }
        if matchesReplacement || isCaptured {
            self.lastOutputIsCovered = true
            self.consecutiveCoveredCaptures += 1
            self.hasError = false
            self.statusMessage = self.isReady ? "Ready to add." : "Understood. Try again."
            return
        }

        guard self.variants.count < CustomDictionaryTrainingMerge.maxSamples else {
            self.lastOutputIsCovered = false
            self.consecutiveCoveredCaptures = 0
            self.hasError = false
            self.statusMessage = "Maximum samples reached."
            return
        }

        self.variants.append(detected)
        self.lastOutputIsCovered = false
        self.consecutiveCoveredCaptures = 0
        self.hasError = false
        self.statusMessage = "New pronunciation captured."
    }

    private func refreshCoverageAfterVariantRemoval() {
        guard !self.lastOutput.isEmpty else { return }
        let matchesReplacement = self.lastOutput.caseInsensitiveCompare(self.intendedText) == .orderedSame
        let isCaptured = self.variants.contains { $0.caseInsensitiveCompare(self.lastOutput) == .orderedSame }
        self.lastOutputIsCovered = matchesReplacement || isCaptured
        if !self.lastOutputIsCovered {
            self.consecutiveCoveredCaptures = 0
        }
    }

    private func persist(triggers: [String], confirmed: [String]) {
        guard self.candidate.negativeCorrection == nil, self.isProfileVisible, !self.isCancelled else { return }
        self.onInteraction?()
        let currentEntries = SettingsStore.shared.customDictionaryEntries
        let updatedExisting = currentEntries.contains {
            $0.replacement.caseInsensitiveCompare(self.intendedText) == .orderedSame
        }
        let mergedEntries = CustomDictionaryTrainingMerge.mergedEntries(
            current: currentEntries,
            replacement: self.intendedText,
            triggers: triggers
        )
        if DictionaryMatcherExperiment.sharedFeaturesEnabled, let evidence = self.candidate.audioEvidence, let entry = mergedEntries.first(where: {
            $0.replacement.caseInsensitiveCompare(self.intendedText) == .orderedSame
        }) {
            // Scheduled work runs after this synchronous text save returns.
            self.audioLearning.learn(
                entry: entry, evidenceID: self.candidate.id, evidence: evidence
            )
        }
        if mergedEntries != currentEntries {
            SettingsStore.shared.customDictionaryEntries = mergedEntries
        }
        let restored = mergedEntries.first {
            !$0.caseSensitive && $0.replacement.caseInsensitiveCompare(self.intendedText) == .orderedSame
        }.map { DictionaryRejectionService.shared.confirm($0, spellings: confirmed) } ?? false
        guard restored || mergedEntries != currentEntries else {
            self.hasError = true
            self.statusMessage = "These spellings are already covered. No new spelling corrections were saved."
            return
        }

        self.archiveThenCompleteSave(title: updatedExisting ? "Dictionary Updated" : "Added to Dictionary")
    }

    func setArchiveWarning(_ warning: String?) {
        guard self.isProfileVisible, !self.isCancelled else { return }
        self.archiveWarning = warning
    }

    private func archiveThenCompleteSave(title: String) {
        guard let example = self.candidate.trainingExample, example.recording.archiveAdmission != nil else {
            self.completeSave(title: title)
            return
        }
        self.capturePhase = .processing
        self.statusMessage = AppLocalization.text("Saving audio locally...")
        let admitted = self.archiveSaves.accept(example, archive: self.archiveExample) { [weak self] warning in
            guard let self, !self.isCancelled, self.isProfileVisible else { return }
            self.capturePhase = .idle
            self.archiveWarning = warning
            self.completeSave(title: title)
        }
        if !admitted {
            self.capturePhase = .idle
            self.archiveWarning = AppLocalization.text("The correction is saved, but its audio example could not be stored.")
            self.completeSave(title: title)
        }
    }

    private func completeSave(title: String) {
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        self.successTitle = title
        self.screen = .success
        self.hasError = false
        self.statusMessage = ""
        self.onSuccess?()
    }
}
