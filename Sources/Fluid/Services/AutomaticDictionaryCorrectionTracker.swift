import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation

struct DictionarySuggestionPolicyConfig {
    var requiredOccurrences = 2
    var occurrenceWindow: TimeInterval = 7 * 24 * 60 * 60
    var dismissedPairCooldown: TimeInterval = 7 * 24 * 60 * 60
    var maximumSessionIgnores = 3
    var retentionDuration: TimeInterval = 30 * 24 * 60 * 60
    var maximumStoredPairs = 200
}

enum AutomaticDictionarySuggestionOutcome {
    case accepted
    case ignored
    case dismissed
    case timedOut
}

@MainActor
final class AutomaticDictionarySuggestionPolicy {
    /// Explicitly nonisolated: on macOS 15.4+ the synthesized main-actor deinit can abort until the OS runtime has the fix (swiftlang/swift#88036).
    nonisolated deinit {}

    static var shared: AutomaticDictionarySuggestionPolicy {
        PrivateProfileObjectCache.value(key: "AutomaticDictionarySuggestionPolicy") {
            let profile = PrivateProfileStorage.current
            return AutomaticDictionarySuggestionPolicy(defaults: PrivateProfileDefaults.bound(to: profile), profile: profile)
        }
    }

    private struct PairRecord: Codable {
        var heardText: String
        var correctedText: String
        var occurrences: [Date] = []
        var lastShownAt: Date?
        var dismissedUntil: Date?
        var isAccepted = false
    }

    private struct PersistedState: Codable {
        var records: [String: PairRecord] = [:]
    }

    private static let defaultsKey = "AutomaticDictionarySuggestionPolicyStateV1"

    private let defaults: UserDefaults
    private let configuration: DictionarySuggestionPolicyConfig
    private let profile: PrivateProfileSnapshot?
    private var retired = false
    private var canAccess: Bool { !self.retired && self.profile.map(PrivateProfileStorage.isReadable) != false }

    func prepareForProfileTransition() {
        self.retired = true
        self.state = PersistedState()
        self.sessionIgnoreCount = 0
    }
    private var state: PersistedState
    private var sessionIgnoreCount = 0

    init(
        defaults: UserDefaults? = nil,
        profile: PrivateProfileSnapshot? = nil,
        configuration: DictionarySuggestionPolicyConfig = .init()
    ) {
        let selected = profile ?? (defaults == nil ? PrivateProfileStorage.current : nil)
        let defaults = defaults ?? PrivateProfileDefaults.bound(to: selected!)
        self.profile = selected
        self.defaults = defaults
        self.configuration = configuration
        if let data = defaults.data(forKey: Self.defaultsKey),
           let state = try? JSONDecoder().decode(PersistedState.self, from: data)
        {
            self.state = state
        } else {
            self.state = PersistedState()
        }
    }

    func shouldShow(
        _ candidate: AutomaticDictionaryCorrectionCandidate,
        requiredOccurrences: Int? = nil,
        now: Date = Date()
    ) -> Bool {
        guard self.canAccess else { return false }
        self.prune(now: now)
        let key = self.key(for: candidate)
        var record = self.state.records[key] ?? PairRecord(
            heardText: candidate.heardText,
            correctedText: candidate.correctedText
        )
        record.occurrences.removeAll { now.timeIntervalSince($0) > self.configuration.occurrenceWindow }
        record.occurrences.append(now)
        self.state.records[key] = record
        self.save()

        let correctedText = self.normalized(candidate.correctedText)
        let occurrenceCount = self.state.records.values
            .filter { self.normalized($0.correctedText) == correctedText }
            .flatMap(\.occurrences)
            .filter { now.timeIntervalSince($0) <= self.configuration.occurrenceWindow }
            .count
        guard !record.isAccepted,
              record.dismissedUntil.map({ $0.timeIntervalSinceReferenceDate <= now.timeIntervalSinceReferenceDate }) ?? true,
              occurrenceCount >= (requiredOccurrences ?? self.configuration.requiredOccurrences),
              self.sessionIgnoreCount < self.configuration.maximumSessionIgnores
        else {
            return false
        }
        return true
    }

    func markShown(_ candidate: AutomaticDictionaryCorrectionCandidate, now: Date = Date()) {
        guard self.canAccess else { return }
        let key = self.key(for: candidate)
        guard var record = self.state.records[key] else { return }
        record.lastShownAt = now
        self.state.records[key] = record
        self.save()
    }

    func record(
        _ outcome: AutomaticDictionarySuggestionOutcome,
        for candidate: AutomaticDictionaryCorrectionCandidate,
        now: Date = Date()
    ) {
        guard self.canAccess else { return }
        let key = self.key(for: candidate)
        guard var record = self.state.records[key] else { return }
        switch outcome {
        case .accepted, .ignored:
            record.isAccepted = true
            record.dismissedUntil = nil
        case .dismissed, .timedOut:
            record.dismissedUntil = now.addingTimeInterval(self.configuration.dismissedPairCooldown)
            self.sessionIgnoreCount += 1
        }
        self.state.records[key] = record
        self.save()
    }

    private func key(for candidate: AutomaticDictionaryCorrectionCandidate) -> String {
        "\(self.normalized(candidate.heardText))\u{1F}\(self.normalized(candidate.correctedText))"
    }

    private func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .lowercased()
    }

    private func prune(now: Date) {
        self.state.records = self.state.records.filter { _, record in
            let latestActivity = ([record.lastShownAt] + record.occurrences.map(Optional.some)).compactMap { $0 }.max()
            return record.isAccepted || latestActivity.map {
                now.timeIntervalSince($0) <= self.configuration.retentionDuration
            } ?? false
        }
        if self.state.records.count > self.configuration.maximumStoredPairs {
            let sortedKeys = self.state.records.keys.sorted {
                (self.state.records[$0]?.lastShownAt ?? .distantPast) >
                    (self.state.records[$1]?.lastShownAt ?? .distantPast)
            }
            let retainedKeys = Set(sortedKeys.prefix(self.configuration.maximumStoredPairs))
            self.state.records = self.state.records.filter { retainedKeys.contains($0.key) }
        }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(self.state) else { return }
        self.defaults.set(data, forKey: Self.defaultsKey)
    }
}

@MainActor
final class AutomaticDictionaryCorrectionTracker {
    static var shared: AutomaticDictionaryCorrectionTracker {
        PrivateProfileObjectCache.value(key: "AutomaticDictionaryCorrectionTracker") { AutomaticDictionaryCorrectionTracker() }
    }

    private struct InsertionSeed {
        let element: AXUIElement
        let pid: pid_t
        let expectedValue: String
        let insertedRange: NSRange
        let textMap: DictionaryCorrectionTextMap
        let selection: NSRange
        let isRich: Bool
    }

    private struct PendingCorrection {
        let id = UUID()
        let beforeValue: String
        var afterValue: String
        let insertedRange: NSRange
        var correctedRange: NSRange?
        let sourceMap: DictionaryCorrectionTextMap
        var followsEcho = false
        var outsideSelection: NSRange?
        /// Where the person typed last, and whether more words followed the first one.
        var end: Int?
        var isTypedOn = false
        /// Letters were typed for it, and the last change took some away at the end of the dictation.
        var isTyped = false
        var isCut = false
    }

    private final class CorrectionApproval {
        let id: UUID
        let text: String
        var isValid = true
        var failedRepeat = false
        var originalRange: NSRange?
        /// Places this correction was repeated in. Offsets are in the dictated text, or in `left.value` once its watch ended.
        var repeats: [DictionaryCorrectionPlace] = []
        var left: (element: AXUIElement, pid: pid_t, value: String, hasExactCaret: Bool)?
        var saved: DictionaryAudioLearningService.SavedCorrection?
        init(id: UUID = UUID(), text: String) { self.id = id; self.text = text }
    }

    private nonisolated struct PendingRepeat: Sendable {
        let id: UUID
        var plan: DictionaryCorrectionReplacementPlan
        let scope: NSRange
        let selectionBefore: NSRange
        let selectionAfter: NSRange
        var isUndo = false
        var isPartial = false

        func limited(to plan: DictionaryCorrectionReplacementPlan) -> Self {
            var limited = self
            limited.plan = plan
            limited.isPartial = true
            return limited
        }
    }

    private struct PendingUndo {
        let approval: CorrectionApproval
        let attempts: Int
        let isComplete: Bool
        let done: (Bool) -> Void
    }

    private struct ObservationSession {
        let element: AXUIElement
        let applicationElement: AXUIElement
        let pid: pid_t
        let observesSelectionChanges: Bool
        let observesFocusChanges: Bool
        var learningRecording: DictionaryLearningRecording?
        var correctionRecording: DictionaryCorrectionRecording?
        let historyCorrection: DictationHistoryCorrectionSession?
        let dictionaryReplacements: [DictionaryHistoryReplacement]
        let knownCanonicalTerms: [String]
        var lastValue: String
        var lastSelection: NSRange
        var insertedRange: NSRange
        var pendingCorrection: PendingCorrection?
        var textMap: DictionaryCorrectionTextMap
        var approvals: [CorrectionApproval] = []
        var repeats = DictionaryCorrectionRepeats()
        /// False in a field that reports the caret before the place where the text really ended.
        let hasExactCaret: Bool
        /// A formatted editor finds each place by its letters, so it needs no exact caret.
        let isRich: Bool
        var earlier: [ObservationSession] = []
        mutating func projectOthers(_ edit: NSRange, length: Int) {
            self.earlier = self.earlier.compactMap { item in
                guard NSIntersectionRange(item.insertedRange, edit).length == 0,
                      let range = DictionaryCorrectionReplacementPlan.project(item.insertedRange, replacing: edit, withLength: length),
                      range.length == item.insertedRange.length else { return nil }
                var result = item
                result.insertedRange = range
                return result
            }
        }
        var pendingRepeat: PendingRepeat?
        /// A write nobody confirmed in time. The field may still show it later.
        var lateRepeat: PendingRepeat?
        var field = DictionaryCorrectionField()
    }

    private nonisolated static let maximumFieldLength = 100_000
    private static let verificationAttempts = 20
    private static let verificationDelayNanoseconds: UInt64 = 50_000_000
    nonisolated static func observationDuration(
        hasVoiceSpellings: Bool,
        originalAudioExpiresAt: Date? = nil,
        now: Date = Date()
    ) -> Duration {
        // Kept replacements need confirmation plus edit debounce. Other audio-backed
        // edits remain observable only while their already-retained evidence is fresh.
        if hasVoiceSpellings { return DictionaryVoiceSpellingLearner.confirmationWindow + .seconds(5) }
        guard let originalAudioExpiresAt else { return .seconds(30) }
        return .seconds(min(DictionaryLearningRecording.lifetime, max(0, originalAudioExpiresAt.timeIntervalSince(now))))
    }

    private static var inactivityFallbackNanoseconds: UInt64 {
        SettingsStore.shared.automaticDictionaryPromptDelay.inactivityNanoseconds
    }

    private var previousField: ObservationSession?
    private var fieldBeforeDictation: (element: AXUIElement, text: String)?
    private var expirePrevious: Task<Void, Never>?
    private var evidenceExpiry: Task<Void, Never>?
    private var polling: Task<Void, Never>?
    private var observationID = UUID()
    private var lease = DictionaryCorrectionLease()
    private var reading = false
    private var readAgain = false
    private var pendingValueEvent = false
    private var observer: AXObserver?
    private var session: ObservationSession?
    private var verificationTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var debounceTask: Task<Void, Never>?
    private var pendingSaves: [(id: UUID, save: @MainActor () -> Void)] = []
    private var preparationTask: Task<Void, Never>?
    private var undoDelays: [UUID: Task<Void, Never>] = [:]
    private var pendingUndo: PendingUndo?
    private var silence: Task<Void, Never>?
    private var isClosing = false
    private(set) var endReason: String?
    private var echoSettlingTask: Task<Void, Never>?
    private var selectionSettlingTask: Task<Void, Never>?
    private var repeatVerificationTask: Task<Void, Never>?
    private var suggestionGeneration = UUID()
    private var correctionRevocations: [UUID: Task<Void, Never>] = [:]
    private let profile = PrivateProfileStorage.current

    private let learning: DictionaryAudioLearningService
    private let overlay: DictionaryCorrectionOverlayController
    private let editor: DictionaryCorrectionEditor?
    private let schedule: DictionaryCorrectionSchedule
    init(editor: DictionaryCorrectionEditor? = nil, learning: DictionaryAudioLearningService? = nil,
         overlay: DictionaryCorrectionOverlayController? = nil,
         schedule: @escaping DictionaryCorrectionSchedule = dictionaryCorrectionSchedule) {
        self.editor = editor
        self.learning = learning ?? .shared
        self.overlay = overlay ?? .shared
        self.schedule = schedule
        guard editor == nil else { return }
        // The person works in another program, and AppKit keeps such news back for as long as this one is not in front.
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(self.layoutChanged),
            name: .init(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, suspensionBehavior: .deliverImmediately)
    }

    private var secondsSinceLastInput: TimeInterval { self.editor?.secondsSinceLastInput ?? PasteVerifier.secondsSinceLastUserInput() }
    private var keysPressed: Int? { self.editor == nil ? PasteVerifier.keysPressed() : self.editor?.keysPressed }

    func settleCorrections() async {
        await self.preparationTask?.value
        for task in Array(self.correctionRevocations.values) { await task.value }
    }


    nonisolated static func shouldObserve(automaticLearningEnabled: Bool, acousticFeedbackEnabled: Bool,
                                         textFeedbackEnabled: Bool, hasHistory: Bool, hasDictionarySubstitutions: Bool) -> Bool {
        automaticLearningEnabled || acousticFeedbackEnabled || hasHistory || (textFeedbackEnabled && hasDictionarySubstitutions)
    }

    func beginObservingInsertion(
        _ insertedText: String, targetPID: pid_t?, learningRecording: DictionaryLearningRecording? = nil,
        historyCorrection: DictationHistoryCorrectionSession? = nil,
        dictionaryReplacements: [DictionaryHistoryReplacement] = [],
        correctionRecording: DictionaryCorrectionRecording? = nil
    ) {
        guard PrivateProfileStorage.isReadable(self.profile), PrivateProfileStorage.acceptsNewWork else { self.skipped("inactive_profile"); return }
        // The new text is already in the field: only what was seen before can finish the old word.
        self.finishObservation()
        guard Self.shouldObserve(automaticLearningEnabled: SettingsStore.shared.automaticDictionaryLearningEnabled,
                  acousticFeedbackEnabled: DictionaryMatcherExperiment.collectNegatives,
                  textFeedbackEnabled: DictionaryMatcherExperiment.collectTextNegatives,
                  hasHistory: historyCorrection != nil, hasDictionarySubstitutions: !dictionaryReplacements.isEmpty),
              !insertedText.isEmpty
        else {
            return
        }

        // An edit is compared with the word lists on the main thread. Load them before it.
        Task { await DictionaryAudioLearningService.prepareSpellingLookup() }
        let knownCanonicalTerms = self.learning.dictionaryEntries.map(\.replacement)
        if let editor {
            guard let seed = Self.anchoredInsertion(insertedText,
                in: editor.snapshot(),
                element: AXUIElementCreateApplication(getpid()),
                pid: getpid()) else { self.skipped("unanchored_insertion"); return }
            self.installObserver(for: seed,
                learningRecording: learningRecording,
                historyCorrection: historyCorrection,
                dictionaryReplacements: dictionaryReplacements,
                knownCanonicalTerms: knownCanonicalTerms,
                correctionRecording: correctionRecording)
            return
        }
        self.verificationTask = Task { @MainActor [weak self] in
            for _ in 0..<Self.verificationAttempts {
                // Give the paste time to land before probing, and keep the synchronous
                // Accessibility round trips off the main thread so they never delay
                // the event tap that delivers the paste itself.
                try? await Task.sleep(nanoseconds: Self.verificationDelayNanoseconds)
                guard !Task.isCancelled, self != nil else { return }
                let seed = await Self.captureAnchoredInsertionOffMain(
                    insertedText: insertedText,
                    targetPID: targetPID
                )
                guard !Task.isCancelled, let self else { return }
                if let seed {
                    self.installObserver(
                        for: seed,
                        learningRecording: DictionaryMatcherExperiment.sharedFeaturesEnabled ? learningRecording : nil,
                        historyCorrection: historyCorrection,
                        dictionaryReplacements: dictionaryReplacements,
                        knownCanonicalTerms: knownCanonicalTerms,
                        correctionRecording: correctionRecording
                    )
                    return
                }
            }
            guard !Task.isCancelled else { return }
            DebugLogger.shared.info("DICTIONARY_CORRECTION observer_skipped reason=unanchored_insertion", source: "DictionaryLearning")
        }
    }

    func cancel() {
        self.previousField = nil
        self.fieldBeforeDictation = nil
        self.expirePrevious?.cancel()
        self.suggestionGeneration = UUID()
        self.preparationTask?.cancel()
        self.preparationTask = nil
        self.pendingSaves.removeAll()
        self.stopObservation("cancelled")
        self.overlay.hideSuggestion()
    }

    func prepareForPrivateProfileTransition() async {
        let tasks = [verificationTask, timeoutTask, debounceTask, repeatVerificationTask, selectionSettlingTask, echoSettlingTask, silence, polling, evidenceExpiry, expirePrevious, preparationTask] +
            (Array(self.undoDelays.values) + Array(self.correctionRevocations.values)).map(Optional.some)
        self.cancel()
        self.undoDelays.values.forEach { $0.cancel() }
        self.undoDelays.removeAll()
        for task in tasks {
            await task?.value
        }
    }

    /// Recording and delivery finish the old edit without cancelling its admitted save.
    /// Even a whole correction can arrive between the last read and the recording shortcut.
    func finishForDictation() {
        defer { self.readFieldBeforeDictation() }
        guard let session = self.session else { return self.finishObservation() }
        guard !self.isClosing else { return }
        self.isClosing = true
        if self.editor?.endsWithModifier ?? PasteVerifier.endsWithModifier() { self.session?.field.countModifier() }
        if let editor = self.editor { return self.finishObservation(reading: editor.snapshot()) }
        let generation = self.observationID, element = session.element, pid = session.pid
        Self.accessibilityProbeQueue.async { [weak self] in
            let snapshot = Self.readSnapshot(element: element, pid: pid)
            DispatchQueue.main.async {
                guard let self, self.observationID == generation else { return }
                self.finishObservation(reading: snapshot)
            }
        }
    }

    /// The field shows this text again once the dictation has been sent. A longer one is not the hint of an empty field.
    private func readFieldBeforeDictation() {
        self.fieldBeforeDictation = nil
        guard SettingsStore.shared.automaticDictionaryLearningEnabled else { return }
        if let editor = self.editor {
            self.fieldBeforeDictation = editor.snapshot().value.flatMap { $0.utf16.count > 300 ? nil : (AXUIElementCreateApplication(getpid()), $0) }
            return
        }
        Self.accessibilityProbeQueue.async { [weak self] in
            guard let element = Self.focusedElementAndPID()?.element, !Self.isSecureTextInput(element),
                  let text = Self.stringValue(of: element), text.utf16.count <= 300 else { return }
            DispatchQueue.main.async { self?.fieldBeforeDictation = (element, text) }
        }
    }

    private func finishObservation(reading snapshot: DictionaryCorrectionSnapshot? = nil) {
        self.isClosing = true
        if let snapshot { self.observe(snapshot) }
        self.endPending()
        self.warnAboutOtherPlaces()
        if var previous = session {
            for index in previous.earlier.indices {
                previous.earlier[index].learningRecording = nil
                previous.earlier[index].correctionRecording = nil
            }
            previous.learningRecording = nil
            previous.correctionRecording = nil
            previous.pendingRepeat = nil
            previous.lateRepeat = nil
            previous.field = .init()
            self.previousField = previous
        }
        self.stopObservation("next_dictation")
        self.expirePrevious?.cancel()
        self.expirePrevious = self.schedule(.seconds(330)) { [weak self] in self?.previousField = nil }
    }

    private func finishPending() {
        guard let pending = self.session?.pendingCorrection else { return }
        self.evaluate(pending)
    }

    /// The text can no longer be read. One key more than it showed has sent it or closed its window.
    /// More of them can be the last letters of the word, and half a word must not be learned. None at all can be
    /// a held Backspace, which counts once and deletes the whole text.
    private func endPending() {
        guard let field = self.session?.field, let pending = self.session?.pendingCorrection else { return }
        let unseen = field.hasLeft ? 1 : self.keysPressed.map { $0 - field.keys + field.guessed } ?? 1
        if unseen == 1 || unseen < 1 && (!pending.isCut || pending.isTyped && self.selectionSettlingTask == nil) {
            // A word that has only lost its end may have been on its way out as well.
            self.evaluate(pending, teaches: !pending.isCut || pending.isTyped)
        } else {
            self.dropPending("word_end_unconfirmed")
        }
    }

    @objc func layoutChanged() {
        if let pressed = self.keysPressed { self.session?.field.countLayoutKey(pressed: pressed) }
    }

    private func dropPending(_ reason: String) {
        guard self.session?.pendingCorrection != nil else { return }
        self.session?.pendingCorrection = nil
        self.debounceTask?.cancel()
        self.skipped(reason)
    }

    /// Keeps the unfinished word until the field answers again.
    private func pause() {
        if self.session?.field.hasLeft == false { self.session?.field.isPaused = true }
        guard self.silence == nil else { return }
        self.silence = self.schedule(DictionaryCorrectionTiming.silenceLimit) { [weak self] in
            if self?.session?.field.hasLeft == true { self?.finishPending() } else { self?.dropPending("word_end_unconfirmed") }
            self?.stopObservation("no_answer")
        }
    }

    private func resume() {
        self.session?.field.isPaused = false
        self.scheduleCandidateEvaluation(for: self.session?.pendingCorrection?.id, after: Self.inactivityFallbackNanoseconds)
    }

    /// A look into another program does not finish the word at once. Nobody types it on there either, so its time runs on.
    private func leaveField(showing value: String) {
        self.session?.field.hasLeft = true
        if self.session?.field.isPaused == true { self.resume() }
        // The field can show the last letters only now.
        if self.session?.pendingCorrection != nil { self.handleObservedValueChange(value) }
    }

    /// Sent, cleared or taken back as a whole.
    private func isDictationGone(from value: String) -> Bool {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return true }
        guard let session = self.session, session.pendingRepeat == nil,
              let change = AutomaticDictionaryCorrectionDetector.textChange(before: session.lastValue, after: value),
              session.field.hasLost(session.insertedRange, by: change, showing: value, selection: session.lastSelection, pressed: self.keysPressed)
        else { return false }
        // One undo in that program can also bring back an earlier text.
        let place = (value as NSString).substring(from: min(session.insertedRange.location, value.utf16.count))
        return value != session.pendingCorrection?.beforeValue && !place.hasPrefix(session.textMap.originalText)
    }

    func observe(_ snapshot: DictionaryCorrectionSnapshot, valueChanged: Bool = false) {
        guard PrivateProfileStorage.isReadable(self.profile), PrivateProfileStorage.acceptsNewWork else {
            self.cancel()
            return
        }
        guard self.session != nil else { return }
        guard !snapshot.secure else { return self.stopObservation("secure_field") }
        guard snapshot.isAnswered else { return self.pause() }
        self.silence?.cancel()
        self.silence = nil
        guard let value = snapshot.value, value.utf16.count <= Self.maximumFieldLength else {
            self.endPending()
            self.stopObservation(snapshot.value == nil ? "field_gone" : "oversize")
            return
        }
        // Sending or clearing the text ends the word. It may move the focus as well.
        guard !self.isDictationGone(from: value) else {
            self.endPending()
            self.stopObservation("cleared")
            return
        }
        guard snapshot.focused || self.session?.pendingRepeat?.plan.text.utf16.elementsEqual(value.utf16) == true else {
            return self.leaveField(showing: value)
        }
        if let field = self.session?.field, field.isPaused || field.hasLeft {
            self.session?.field.comeBack(pressed: snapshot.keys)
            self.resume()
        }
        let selection = snapshot.selection.flatMap { DictionaryCorrectionReplacementPlan.isValid($0, in: value) ? $0 : nil }
        let last = self.session?.lastSelection
        let moved = selection.map { $0 != last } ?? false
        let edit = DictionaryCorrectionTiming.edit(from: self.session?.lastValue ?? value, to: value, at: last, endingAt: selection,
            within: self.session?.pendingRepeat == nil ? self.session?.insertedRange : nil, isEvent: valueChanged)
        let change = edit.change, sameText = change == nil
        if let selected = edit.selected { self.session?.textMap.protectSelection(selected) }
        if let pressed = self.keysPressed {
            self.session?.field.count(change, from: last, to: selection, pressed: pressed, began: snapshot.keys,
                isRested: snapshot.isRested ?? (self.secondsSinceLastInput >= 0.35))
        }
        if valueChanged, sameText, moved, let selection, selection.length == 0,
           self.session?.pendingRepeat == nil, let scope = self.session?.insertedRange,
           selection.location > scope.location, selection.location <= NSMaxRange(scope) {
            // Some editors omit selection notifications even for a paste
            // over exactly the same letters. Only protect the edge they report.
            self.session?.textMap.protectSelection(.init(location: selection.location - scope.location - 1, length: 1))
        }
        if let caret = selection ?? change.map({ NSRange(location: NSMaxRange($0.newRange), length: 0) }) { self.session?.lastSelection = caret }
        // AX can expose a new caret before the text of that keystroke. Never
        // replace the whole dictation from this mixed snapshot.
        if moved || !sameText, self.session?.pendingRepeat == nil {
            self.waitForStableField()
        }
        self.handleObservedValueChange(value, change: change)
        if let pending = self.session?.pendingCorrection, self.session?.hasExactCaret == true {
            let delay = DictionaryCorrectionTiming.delay(selection: selection,
                candidate: pending.correctedRange,
                inactivity: Self.inactivityFallbackNanoseconds)
            if delay == 0 {
                // A different value and a caret already past its end may be
                // from two consecutive keystrokes, or the last letters are still on
                // their way. Wait for a consistent read.
                let isShown = self.keysPressed.map { $0 <= self.session?.field.keys ?? 0 } ?? moved
                if sameText, isShown || self.selectionSettlingTask == nil && pending.outsideSelection == selection {
                    self.finishPending()
                } else {
                    self.session?.pendingCorrection?.outsideSelection = selection
                }
            } else if sameText, moved, pending.correctedRange != nil {
                self.scheduleCandidateEvaluation(for: pending.id, after: delay)
            }
        }
        self.propagateAcceptedCorrections()
    }

    private func waitForStableField(_ delay: Duration = .milliseconds(350)) {
        self.selectionSettlingTask?.cancel()
        self.selectionSettlingTask = self.schedule(delay) { [weak self] in
            guard let self else { return }
            self.selectionSettlingTask = nil
            if let editor = self.editor { self.observe(editor.snapshot()) } else { self.requestSnapshot() }
        }
    }

    private func skipped(_ reason: String) {
        DebugLogger.shared.info("DICTIONARY_CORRECTION skipped reason=\(reason)", source: "DictionaryLearning")
    }

    private func handleObservedValueChange(_ currentValue: String, change known: AutomaticDictionaryTextChange? = nil) {
        guard var session = self.session, !currentValue.utf16.elementsEqual(session.lastValue.utf16) else { return }
        if let late = session.lateRepeat, session.pendingRepeat == nil {
            session.lateRepeat = nil
            if late.plan.isCurrent(in: session.lastValue), late.plan.text.utf16.elementsEqual(currentValue.utf16) { session.pendingRepeat = late }
        }
        if let pending = session.pendingRepeat {
            self.repeatVerificationTask?.cancel()
            self.repeatVerificationTask = nil
            session.pendingRepeat = nil
            if pending.plan.text.utf16.elementsEqual(currentValue.utf16) {
                guard self.commitRepeat(pending, to: &session) else { return self.stopObservation("repeat_mapping") }
                self.session = session
                self.echoSettlingTask?.cancel()
                self.echoSettlingTask = self.schedule(.milliseconds(350)) { [weak self] in self?.echoSettlingTask = nil }
            } else if self.pendingUndo == nil, self.secondsSinceLastInput < 0.35, Self.isWritten(pending, in: currentValue, before: session.lastValue) {
                // The person has typed on since. That is an edit like any other.
                guard self.commitRepeat(pending, to: &session) else { return self.stopObservation("repeat_mapping") }
                self.session = session
                self.handleObservedValueChange(currentValue)
            } else {
                // A normalized echo or an edit racing the write is not a new approval.
                let undo = self.pendingUndo
                self.pendingUndo = nil
                guard self.absorb(currentValue, after: pending, into: &session) else { return self.stopObservation("repeat_mapping") }
                self.session = session
                if let undo { self.retryUndo(undo.approval, attempts: undo.attempts, done: undo.done) } else { self.repeatFailed(pending) }
                self.session?.lateRepeat = nil
            }
            return
        }
        guard let difference = known ?? AutomaticDictionaryCorrectionDetector.textChange(before: session.lastValue, after: currentValue,
            endingAt: session.lastSelection.length == 0 ? session.lastSelection.location : nil) else { return }
        if let (word, rest) = DictionaryCorrectionTiming.separate(difference, in: currentValue, candidate: session.pendingCorrection?.correctedRange) {
            self.handleObservedValueChange((currentValue as NSString).replacingCharacters(in: rest.newRange, with: ""), change: word)
            return self.handleObservedValueChange(currentValue, change: rest)
        }
        let change = DictionaryCorrectionTiming.alignSpace(difference, in: currentValue, candidate: session.pendingCorrection?.correctedRange)
        let joinsPhrase = session.pendingCorrection?.correctedRange.map {
            DictionaryCorrectionTiming.joinsPhrase(change, in: currentValue, candidate: $0)
        } ?? false
        let endContinuation = AutomaticDictionaryCorrectionDetector.isWordContinuationAtInsertedRangeEnd(
            change, after: currentValue, insertedRange: session.insertedRange)
        let inside = AutomaticDictionaryCorrectionDetector.isChangeInsideInsertedRange(
            change, insertedRange: session.insertedRange, allowsInsertionAtEnd: endContinuation || joinsPhrase)
        if !inside, session.pendingCorrection?.correctedRange == nil {
            session.pendingCorrection = nil
            self.debounceTask?.cancel()
        }
        if let pending = session.pendingCorrection {
            let continues = pending.correctedRange.map {
                joinsPhrase || AutomaticDictionaryCorrectionDetector.changeContinuesCandidate(change, after: currentValue, candidateRange: $0)
            } ?? inside
            if !inside || !continues || DictionaryCorrectionTiming.isFullStop(in: currentValue, before: session.lastValue, typedUpTo: pending.end) {
                self.finishPending()
                guard let active = self.session else { return }
                session = active
            }
        }

        // Switch only to another proven dictation in the same field. Never extend a
        // recording's origin or audio range across the user's surrounding text.
        if !inside, let index = session.earlier.firstIndex(where: {
            AutomaticDictionaryCorrectionDetector.isChangeInsideInsertedRange(change,
                insertedRange: $0.insertedRange,
                allowsInsertionAtEnd: AutomaticDictionaryCorrectionDetector.isWordContinuationAtInsertedRangeEnd(
                    change, after: currentValue, insertedRange: $0.insertedRange))
        }) {
            var earlier = session.earlier.remove(at: index)
            earlier.lastValue = session.lastValue
            earlier.lastSelection = session.lastSelection
            earlier.field = session.field
            earlier.earlier = session.earlier
            session.earlier = []
            earlier.earlier.append(session)
            self.session = earlier
            self.handleObservedValueChange(currentValue)
            return
        }
        session.projectOthers(change.oldRange, length: change.newRange.length)
        guard inside else {
            guard let shifted = DictionaryCorrectionTiming.shiftedInsertion(session.insertedRange, for: change) else {
                return self.stopObservation("overlap_outside_dictation")
            }
            session.insertedRange = shifted
            session.lastValue = currentValue
            self.session = session
            self.skipped("outside_dictation")
            return
        }
        if let recording = session.learningRecording { DictionaryVoiceSpellingLearner.shared.cancel(recordingID: recording.id) }
        let sourceMap = session.textMap
        let local = NSRange(location: change.oldRange.location - session.insertedRange.location, length: change.oldRange.length)
        let inserted = (currentValue as NSString).substring(with: change.newRange)
        // With a delayed selection the diff for "Orbit" -> "Orbit Desk"
        // may be the insertion of "Desk " after the existing space. Preserve
        // the shared prefix when a whole phrase arrived in one notification.
        if local.length == 0, local.location > 1, inserted.count > 1, inserted.last?.isWhitespace == true,
           (session.textMap.text as NSString).character(at: local.location - 1) == 32 {
            session.textMap.protectSelection(.init(location: local.location - 2, length: 1))
        }
        guard session.textMap.replace(range: local, replacement: inserted, isTyped: true) else {
            return self.stopObservation("unmappable_edit")
        }
        let before = session.lastValue
        let insertion = session.insertedRange
        session.insertedRange.length += change.newRange.length - change.oldRange.length
        session.lastValue = currentValue
        if inserted.isEmpty, session.textMap.text.isEmpty {
            self.session = session
            return self.stopObservation("deleted_dictation")
        }
        let separator = change.oldRange.length == 0 && !inserted.isEmpty && inserted.allSatisfy { $0.isWhitespace || $0.isPunctuation && !"'’-#&".contains($0) }
        if separator, session.pendingCorrection == nil {
            self.session = session
            self.skipped("separator")
            return
        }
        var pending = session.pendingCorrection ?? PendingCorrection(beforeValue: before,
            afterValue: currentValue,
            insertedRange: insertion,
            correctedRange: nil,
            sourceMap: sourceMap)
        pending.followsEcho = self.echoSettlingTask != nil && self.secondsSinceLastInput >= 0.35
        pending.outsideSelection = nil
        pending.afterValue = currentValue
        pending.end = NSMaxRange(change.newRange)
        pending.isTypedOn = pending.isTypedOn || joinsPhrase
        pending.isTyped = pending.isTyped || !inserted.isEmpty
        pending.isCut = inserted.isEmpty && change.newRange.location == NSMaxRange(session.insertedRange)
        pending.correctedRange = AutomaticDictionaryCorrectionDetector.correctedTokenRange(before: pending.beforeValue, after: currentValue, endingAt: pending.end)
        session.pendingCorrection = pending
        self.session = session
        if inserted.last == "." {
            // The sentence has ended, or a name goes on: "Node.js".
            self.scheduleCandidateEvaluation(for: pending.id, after: 600_000_000)
        } else if inserted.last.map(AutomaticDictionaryCorrectionDetector.endsWord) == true || joinsPhrase &&
            AutomaticDictionaryCorrectionDetector.isNameFinished(before: pending.beforeValue, after: currentValue, endingAt: pending.end) {
            self.finishPending()
        } else {
            self.scheduleCandidateEvaluation(for: pending.id, after: Self.inactivityFallbackNanoseconds)
        }
    }

    /// Keep AX reads ordered off the main thread. Coalesce bursts to one in-flight
    /// read and one follow-up without moving the original inactivity deadline.
    func requestSnapshot(valueChanged: Bool = false) {
        guard let session = self.session, self.editor == nil else { return }
        self.pendingValueEvent = self.pendingValueEvent || valueChanged
        if self.reading { self.readAgain = true; return }
        self.reading = true
        let receivedValue = self.pendingValueEvent
        self.pendingValueEvent = false
        let generation = self.observationID
        let element = session.element, pid = session.pid
        Self.accessibilityProbeQueue.async { [weak self] in
            let result = Self.readSnapshot(element: element, pid: pid)
            DispatchQueue.main.async {
                guard let self, self.observationID == generation else { return }
                self.reading = false
                self.observe(result, valueChanged: receivedValue)
                if self.readAgain { self.readAgain = false; self.requestSnapshot() }
            }
        }
    }

    private nonisolated static func readSnapshot(element: AXUIElement, pid: pid_t) -> DictionaryCorrectionSnapshot {
        let keys = PasteVerifier.keysPressed(), isRested = PasteVerifier.secondsSinceLastUserInput() >= 0.35
        // A program that has quit gives the same error as a busy one.
        let silent = DictionaryCorrectionSnapshot(value: nil, selection: nil, isAnswered: PasteVerifier.hasQuit(pid), keys: keys)
        var subrole: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole) == .cannotComplete { return silent }
        guard !self.isSecureTextInput(element) else { return .init(value: nil, selection: nil, secure: true) }
        var value: CFTypeRef?
        let caret = self.selectedRange(of: element)
        let result = AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value)
        guard result == .success || result == .invalidUIElement else { return silent }
        // A key can arrive in between. The text and the caret then belong to different moments.
        let selection = self.selectedRange(of: element)
        let focus = self.focusedElementAndPID()
        return .init(value: value as? String,
            selection: selection == caret ? selection : nil,
            focused: focus.map { $0.pid == pid && CFEqual($0.element, element) } ?? false,
            keys: keys,
            isRested: isRested)
    }

    private nonisolated static let accessibilityProbeQueue = DispatchQueue(
        label: "com.fluidvoice.dictionary-correction.ax-probe",
        qos: .userInitiated
    )

    private nonisolated static func captureAnchoredInsertionOffMain(
        insertedText: String,
        targetPID: pid_t?
    ) async -> InsertionSeed? {
        await withCheckedContinuation { continuation in
            self.accessibilityProbeQueue.async {
                continuation.resume(
                    returning: self.captureAnchoredInsertion(insertedText: insertedText, targetPID: targetPID)
                )
            }
        }
    }

    private nonisolated static func captureAnchoredInsertion(
        insertedText: String,
        targetPID: pid_t?
    ) -> InsertionSeed? {
        guard let focus = focusedElementAndPID(),
              targetPID == nil || focus.pid == targetPID,
              !Self.isSecureTextInput(focus.element),
              let value = stringValue(of: focus.element),
              (value as NSString).length <= Self.maximumFieldLength,
              let selectedRange = Self.selectedRange(of: focus.element),
              selectedRange.length == 0
        else {
            return nil
        }

        return self.anchoredInsertion(insertedText, in: .init(value: value, selection: selectedRange, isRich: Self.webField(focus.element) == .rich),
            element: focus.element, pid: focus.pid)
    }

    private nonisolated static func anchoredInsertion(_ insertedText: String, in snapshot: DictionaryCorrectionSnapshot,
                                                      element: AXUIElement, pid: pid_t) -> InsertionSeed? {
        guard !snapshot.secure, snapshot.focused, let value = snapshot.value, value.utf16.count <= self.maximumFieldLength,
              let selectedRange = snapshot.selection, selectedRange.length == 0 else { return nil }
        guard let insertedRange = DictionaryCorrectionAnchor.range(of: insertedText, value: value, caret: selectedRange.location),
              let map = DictionaryCorrectionTextMap(delivered: insertedText, shown: (value as NSString).substring(with: insertedRange)) else { return nil }

        return InsertionSeed(
            element: element,
            pid: pid,
            expectedValue: value,
            insertedRange: insertedRange,
            textMap: map,
            selection: selectedRange,
            isRich: snapshot.isRich
        )
    }

    private func installObserver(
        for seed: InsertionSeed,
        learningRecording: DictionaryLearningRecording?,
        historyCorrection: DictationHistoryCorrectionSession?,
        dictionaryReplacements: [DictionaryHistoryReplacement],
        knownCanonicalTerms: [String],
        correctionRecording: DictionaryCorrectionRecording?
    ) {
        self.verificationTask = nil
        let applicationElement = AXUIElementCreateApplication(seed.pid)
        var selectionResult = AXError.failure, focusResult = AXError.failure
        if self.editor == nil {
            // These calls run on the main thread. Reads and writes do not, and may wait for a busy program.
            AXUIElementSetMessagingTimeout(seed.element, 0.08)
            AXUIElementSetMessagingTimeout(applicationElement, 0.08)
            defer { AXUIElementSetMessagingTimeout(seed.element, 1) }
            var createdObserver: AXObserver?
            let createResult = AXObserverCreate(seed.pid, automaticDictionaryAXObserverCallback, &createdObserver)
            guard createResult == .success, let createdObserver else {
                DebugLogger.shared.info("DICTIONARY_CORRECTION observer_skipped reason=observer_creation", source: "DictionaryLearning")
                return
            }

            let context = Unmanaged.passUnretained(self).toOpaque()
            let addResult = AXObserverAddNotification(
                createdObserver,
                seed.element,
                kAXValueChangedNotification as CFString,
                context
            )
            if addResult != .success { self.skipped("polling_without_value_notification") }

            selectionResult = AXObserverAddNotification(
                createdObserver,
                seed.element,
                kAXSelectedTextChangedNotification as CFString,
                context
            )
            focusResult = AXObserverAddNotification(
                createdObserver,
                applicationElement,
                kAXFocusedUIElementChangedNotification as CFString,
                context
            )

            self.observer = createdObserver
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(createdObserver), .commonModes)
        }
        var earlier: [ObservationSession] = []
        if let prior = self.previousField, prior.pid == seed.pid, CFEqual(prior.element, seed.element),
           let edit = AutomaticDictionaryCorrectionDetector.textChange(before: prior.lastValue, after: seed.expectedValue),
           edit.newRange.location >= seed.insertedRange.location, NSMaxRange(edit.newRange) <= NSMaxRange(seed.insertedRange) {
            for var item in (prior.earlier + [prior]).suffix(7) {
                guard NSIntersectionRange(item.insertedRange, edit.oldRange).length == 0,
                      let range = DictionaryCorrectionReplacementPlan.project(item.insertedRange, replacing: edit.oldRange, withLength: edit.newRange.length),
                      NSIntersectionRange(range, seed.insertedRange).length == 0,
                      DictionaryCorrectionReplacementPlan.isValid(range, in: seed.expectedValue),
                      (seed.expectedValue as NSString).substring(with: range) == item.textMap.text else { continue }
                item.earlier = []
                item.lastValue = ""
                item.insertedRange = range
                earlier.append(item)
            }
        }
        self.previousField = nil
        self.expirePrevious?.cancel()
        self.session = ObservationSession(
            element: seed.element,
            applicationElement: applicationElement,
            pid: seed.pid,
            observesSelectionChanges: selectionResult == .success,
            observesFocusChanges: focusResult == .success,
            learningRecording: learningRecording,
            correctionRecording: correctionRecording,
            historyCorrection: historyCorrection,
            dictionaryReplacements: dictionaryReplacements,
            knownCanonicalTerms: knownCanonicalTerms,
            lastValue: seed.expectedValue,
            lastSelection: seed.selection,
            insertedRange: seed.insertedRange,
            pendingCorrection: nil,
            textMap: seed.textMap,
            hasExactCaret: seed.selection.location >= NSMaxRange(seed.insertedRange),
            isRich: seed.isRich
        )
        self.session?.field = .init(keys: self.keysPressed ?? 0)
        if let before = self.fieldBeforeDictation, CFEqual(before.element, seed.element), before.text != seed.expectedValue {
            self.session?.field.textBefore = before.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        self.fieldBeforeDictation = nil
        // Such a caret cannot be put back after a write.
        if let session = self.session, !session.hasExactCaret, !session.isRich { self.session?.repeats.stop() }

        self.session?.earlier = earlier
        if let learningRecording {
            DictionaryVoiceSpellingLearner.shared.propose(learningRecording.alignment.voiceSpellings, recordingID: learningRecording.id)
        }
        let hasOriginalAudio = learningRecording?.samples.isEmpty == false
        let evidenceDuration = Self.observationDuration(
            hasVoiceSpellings: learningRecording?.alignment.voiceSpellings.isEmpty == false,
            originalAudioExpiresAt: hasOriginalAudio ? learningRecording?.expiresAt : nil
        )
        let duration: Duration = .seconds(330)
        self.evidenceExpiry = self.schedule(evidenceDuration) { [weak self] in
            self?.session?.learningRecording = nil
            self?.session?.correctionRecording = nil
            guard let indices = self?.session?.earlier.indices else { return }
            for index in indices {
                self?.session?.earlier[index].learningRecording = nil
                self?.session?.earlier[index].correctionRecording = nil
            }
        }
        if self.editor == nil {
            self.requestSnapshot()
            self.polling = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    // Some programs tell nothing about their changes, and a word can be sent as soon as it is typed.
                    let delay = self?.session?.pendingCorrection == nil ? 250 : 100
                    do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                    guard let self, self.session != nil else { return }
                    if !self.reading { self.requestSnapshot() }
                }
            }
        }
        DebugLogger.shared.info(
            "DICTIONARY_CORRECTION observer_admitted seconds=\(duration.components.seconds) originalAudio=\(hasOriginalAudio)",
            source: "DictionaryLearning"
        )
        self.timeoutTask = self.schedule(duration) { [weak self] in
            guard let self else { return }
            self.endPending()
            self.stopObservation("expired")
        }
    }

    private func scheduleCandidateEvaluation(for pendingID: UUID?, after delay: UInt64, isLast: Bool = false) {
        guard let pendingID else { return }
        self.debounceTask?.cancel()
        self.debounceTask = self.schedule(.nanoseconds(delay)) { [weak self] in
            guard let self,
                  self.session?.field.isPaused == false,
                  let pending = self.session?.pendingCorrection,
                  pending.id == pendingID
            else {
                return
            }
            let isEmptied = pending.correctedRange.map { AutomaticDictionaryCorrectionDetector.isEmptied($0, in: pending.afterValue) } == true
            if !isLast, isEmptied || !pending.isTyped, self.detected(in: pending) == nil {
                // A word was deleted and none typed yet. The person may be looking the right one up.
                return self.scheduleCandidateEvaluation(for: pendingID, after: 60_000_000_000, isLast: true)
            }
            self.evaluate(pending)
            self.propagateAcceptedCorrections()
        }
    }

    private func detected(in pending: PendingCorrection) -> AutomaticDictionaryCorrectionCandidate? {
        func detect(terms: [String]) -> AutomaticDictionaryCorrectionCandidate? {
            AutomaticDictionaryCorrectionDetector.candidate(
                before: pending.beforeValue,
                after: pending.afterValue,
                insertedRange: pending.insertedRange,
                allowsInsertionAtEnd: true,
                knownCanonicalTerms: terms,
                endingAt: pending.end,
                isTypedOn: pending.isTypedOn
            )
        }
        let terms = self.session?.knownCanonicalTerms ?? []
        let candidate = detect(terms: terms)
        guard let candidate, let range = candidate.sourceUTF16Range, candidate.addedStart.isEmpty else { return candidate }
        for approval in self.session?.approvals ?? [] where approval.isValid {
            guard let original = approval.originalRange,
                  let phrase = pending.sourceMap.revisedPhrase(approval.text,
                      original: original,
                      editing: range,
                      heard: candidate.heardText,
                      replacement: candidate.correctedText) else { continue }
            // Reuse the compound detector's range, boundary and ambiguity checks. The
            // proposed spelling is local to this edit and is never a dictionary rule.
            return detect(terms: terms + [phrase])
        }
        return candidate
    }

    private func evaluate(_ pending: PendingCorrection, teaches: Bool = true) {
        self.debounceTask?.cancel()
        self.debounceTask = nil
        self.session?.pendingCorrection = nil
        guard PrivateProfileStorage.isReadable(self.profile), PrivateProfileStorage.acceptsNewWork else {
            self.skipped("stale_profile")
            return
        }
        var detected = self.detected(in: pending)
        // An added or removed word only updates this occurrence in history. It can
        // reject a dictionary substitution, never teach a spelling or cause a repeat.
        let edited = detected ?? (pending.isTyped ? [pending.end] : [pending.end, nil]).lazy.compactMap { end in
            AutomaticDictionaryCorrectionDetector.candidate(
                before: pending.beforeValue,
                after: pending.afterValue,
                insertedRange: pending.insertedRange,
                allowsInsertionAtEnd: true,
                allowsAddedWords: true,
                endingAt: end
            )
        }.first
        if !teaches { detected = nil }
        guard var candidate = edited, let range = candidate.sourceUTF16Range,
              let original = pending.sourceMap.originalWords(for: range),
              let span = Range(original, in: pending.sourceMap.originalText) else {
            self.skipped(AutomaticDictionaryCorrectionDetector.refusal(before: pending.beforeValue,
                after: pending.afterValue,
                insertedRange: pending.insertedRange,
                knownCanonicalTerms: self.session?.knownCanonicalTerms ?? [],
                endingAt: pending.end))
            return
        }
        let heard = String(pending.sourceMap.originalText[span]), addedStart = candidate.addedStart
        let previous = self.session?.approvals.first { $0.isValid && $0.originalRange == original }
        if let previous, previous.text == candidate.correctedText { self.skipped("duplicate_event"); return }
        if heard == candidate.correctedText {
            self.session?.repeats.accept(heard: candidate.heardText, corrected: heard, sourceRange: original, isRepeated: false)
            let wasRepeated = previous?.repeats.isEmpty == false
            if let previous {
                self.revoke(previous)
                self.undoRepeats(previous)
            }
            _ = self.session?.historyCorrection?.apply(originalDeliveredRange: original, replacement: heard, replacesAllOccurrences: wasRepeated)
            self.skipped("restored_original")
            return
        }
        // A field may autocorrect the just-written batch and emit another
        // input. Do not amplify that immediate reaction into a new rule.
        if pending.followsEcho, previous != nil {
            self.skipped("possible_editor_echo")
            return
        }
        // The other occurrences hold the dictated spelling until a repeat has reached them.
        let repeatSource = previous.map { $0.repeats.isEmpty ? heard : $0.text } ?? heard
        if heard != candidate.heardText {
            guard DictionaryCorrectionEditPolicy.isTerm(heard) else { self.skipped("no_spoken_origin"); return }
            candidate = .init(heardText: heard, correctedText: candidate.correctedText, sourceUTF16Range: range)
        }
        if detected != nil, let previous { self.revoke(previous) }
        if detected != nil, DictionaryKnownWords.isOnlyCapitalized(heard, candidate.correctedText) {
            self.skipped("ordinary_capital")
            detected = nil
        } else if detected != nil, DictionaryKnownWords.changesMeaning(heard, candidate.correctedText,
            startsSentence: DictionaryCorrectionReplacementPlan.beginsSentence(
                NSRange(location: pending.insertedRange.location + range.location, length: range.length), in: pending.beforeValue)) {
            self.skipped("ordinary_words")
            detected = nil
        }
        candidate.observationID = "\(self.session?.learningRecording?.id.uuidString ?? self.observationID.uuidString):\(original.location):\(original.length)"
        DictionaryVoiceSpellingLearner.shared.reject(editedText: candidate.heardText)
        var context: DictionaryLearningCorrectionContext?
        if DictionaryMatcherExperiment.sharedFeaturesEnabled, let recording = self.session?.learningRecording {
            let before = pending.beforeValue as NSString
            let insertion = pending.insertedRange
            if insertion.location >= 0, insertion.location <= before.length,
               insertion.length >= 0, insertion.length <= before.length - insertion.location
            {
                if let original = pending.sourceMap.originalRange(for: range) {
                    context = DictionaryLearningCorrectionContext(
                        recording: recording, delivered: pending.sourceMap.originalText, selected: original,
                        replacements: self.session?.dictionaryReplacements ?? []
                    )
                }
            }
        }
        // This is the same explicit user edit as History Save. Mirror it before
        // asynchronous dictionary/audio work, whose failure or Undo must not put
        // the incorrect text back into history.
        var dictionaryRejection: DictionaryHistoryReplacement?
        do {
            let historyCandidate = candidate, originalRange = original
            let history = self.session?.historyCorrection
            dictionaryRejection = DictionaryReplacementTrace.rejection(in: self.session?.dictionaryReplacements ?? [],
                originalRange: originalRange, replacement: historyCandidate.correctedText) ??
                history?.dictionaryRejection(originalDeliveredRange: originalRange, replacement: historyCandidate.correctedText)
            let repeatInHistory = detected != nil && dictionaryRejection == nil && self.session.map {
                $0.repeats.canRepeat(repeatSource,
                    as: historyCandidate.correctedText,
                    correctedAt: originalRange,
                    in: $0.textMap)
            } != false
            let applied = history?.apply(originalDeliveredRange: originalRange,
                replacement: historyCandidate.correctedText,
                replacesAllOccurrences: repeatInHistory) == true
            if !addedStart.isEmpty {
                _ = history?.apply(originalDeliveredRange: originalRange, replacement: addedStart + historyCandidate.correctedText, replacesAllOccurrences: false)
            }
            if let hit = dictionaryRejection {
                let approval = CorrectionApproval(text: historyCandidate.correctedText)
                approval.originalRange = original
                self.session?.approvals.removeAll { !$0.isValid && $0.repeats.isEmpty }
                self.session?.approvals.append(approval)
                let profile = self.profile, service = DictionaryRejectionService.shared
                _ = service.enqueue(hit, corrected: historyCandidate.correctedText, profile: profile, isValid: { approval.isValid })
            }
            if history != nil, !applied { DebugLogger.shared.debug("History correction skipped because its snapshot changed", source: "DictionaryLearning") }
        }

        // Rejecting a proven substitution is negative feedback for that word,
        // never a positive pronunciation enrollment for the replacement text.
        if dictionaryRejection != nil || detected == nil {
            if detected == nil, let current = self.session?.textMap.currentRange(forOriginal: original) {
                self.session?.textMap.protectSelection(current)
            }
            self.session?.repeats.accept(heard: candidate.heardText, corrected: candidate.correctedText, sourceRange: original, isRepeated: false)
            self.skipped(dictionaryRejection == nil ? "history_only" : "rejected_substitution")
            return
        }

        if let recording = self.session?.correctionRecording {
            let detected = candidate
            let after = pending.afterValue as NSString
            let newLength = pending.insertedRange.length + after.length - (pending.beforeValue as NSString).length
            if pending.insertedRange.location >= 0, pending.insertedRange.location <= after.length,
               newLength > 0, newLength <= after.length - pending.insertedRange.location {
                let insertion = after.substring(with: NSRange(location: pending.insertedRange.location, length: newLength))
                candidate.trainingExample = DictionaryCorrectionExample.make(id: detected.id,
                    recording: recording,
                    before: pending.sourceMap.originalText, after: insertion,
                    insertedRange: NSRange(location: 0, length: pending.sourceMap.originalText.utf16.count),
                    heardWord: detected.heardText, correctedWord: detected.correctedText)
            }
        }

        if !SettingsStore.shared.automaticDictionaryLearningEnabled,
           let context, DictionaryMatcherExperiment.collectNegatives,
           !SettingsStore.shared.shouldShowOnboarding, !AppServices.shared.asr.isRunning,
           !self.overlay.isPresented,
           let negative = DictionaryNegativeEvidenceResolver.resolve(context: context, heard: candidate.heardText, corrected: candidate.correctedText)
        {
            var prepared = candidate
            prepared.negativeCorrection = negative
            self.overlay.show(candidate: prepared) { _ in }
            return
        }

        guard SettingsStore.shared.automaticDictionaryLearningEnabled,
              !SettingsStore.shared.shouldShowOnboarding
        else {
            DebugLogger.shared.info("DICTIONARY_CORRECTION suggestion_skipped reason=inactive", source: "DictionaryLearning")
            return
        }
        let approval = CorrectionApproval(id: candidate.id, text: candidate.correctedText)
        self.session?.approvals.removeAll { !$0.isValid && $0.repeats.isEmpty }
        self.session?.approvals.append(approval)
        approval.originalRange = original
        self.session?.repeats.accept(heard: repeatSource,
            corrected: candidate.correctedText,
            sourceRange: original,
            isRepeated: true,
            id: approval.id)
        if let map = self.session?.textMap, self.session?.repeats.isStopped == true,
           !DictionaryCorrectionReplacementPlan.unfinishedRanges(of: repeatSource, replacement: candidate.correctedText, in: map.text,
               scope: NSRange(location: 0, length: map.text.utf16.count), ignoringCase: true).isEmpty { approval.failedRepeat = true }
        guard self.pendingSaves.count < 32 else {
            self.skipped("preparation_capacity")
            self.overlay.show(candidate: candidate) { _ in }
            return
        }
        let archiveWasRequested = candidate.trainingExample?.recording.archiveAdmission != nil
        let pendingArchive = candidate.trainingExample.flatMap { DictionaryCorrectionArchiveSaveCoordinator.shared.holdForCommit($0) }
        var wordCandidate = candidate
        wordCandidate.trainingExample = nil
        let evidence = context.flatMap { self.evidence(for: $0) }
        // Only live approvals occupy a slot. A revision releases its predecessor's
        // evidence immediately, even if the spelling lookup has not run yet.
        self.pendingSaves.append((approval.id, { [weak self] in
            self?.saveApproved(wordCandidate, approval: approval, evidence: evidence, pendingArchive: pendingArchive, archiveWasRequested: archiveWasRequested)
        }))
        guard self.preparationTask == nil else { return }
        let generation = self.suggestionGeneration
        self.preparationTask = Task { @MainActor [weak self] in
            await DictionaryAudioLearningService.prepareSpellingLookup()
            guard let self else { return }
            defer {
                if self.suggestionGeneration == generation { self.preparationTask = nil }
            }
            while !Task.isCancelled, self.suggestionGeneration == generation, !self.pendingSaves.isEmpty {
                // A previous spelling may still own the trigger needed by the next save.
                if let revocation = self.correctionRevocations.values.first {
                    await revocation.value
                    continue
                }
                self.pendingSaves.removeFirst().save()
                if !self.pendingSaves.isEmpty { await Task.yield() }
            }
        }
    }

    private func saveApproved(_ candidate: AutomaticDictionaryCorrectionCandidate, approval: CorrectionApproval, evidence: DictionaryLearningAudioEvidence?,
        pendingArchive: DictionaryCorrectionArchiveSaveCoordinator.PendingExample? = nil, archiveWasRequested: Bool = false) {
        guard approval.isValid, approval.saved == nil, SettingsStore.shared.automaticDictionaryLearningEnabled,
              PrivateProfileStorage.isReadable(self.profile), PrivateProfileStorage.acceptsNewWork else { return }
        if let receipt = self.learning.saveCorrectionWithoutAudio(candidate: candidate,
            evidenceID: approval.id,
            learnSpelling: true,
            isValid: { approval.isValid }) {
            approval.saved = receipt
            // The row keeps the approval, so its places can be put back after the watch ended.
            self.overlay.showSavedCorrection(receipt) { [weak self] done in
                guard let self else { return done(false) }
                approval.isValid = false
                self.session?.repeats.cancel(approval.id)
                self.undoRepeats(approval, done: done)
            }
            if !approval.repeats.isEmpty { self.overlay.setRepeated(receiptID: approval.id) }
            if approval.failedRepeat { self.overlay.setRepeatWarning(true, receiptID: approval.id) }
            if let evidence {
                let profile = self.profile
                let admitted = self.learning.enqueue(entry: receipt.entry,
                    evidenceID: receipt.id,
                    explicitHistory: false,
                    retainedEvidenceBytes: DictionaryAudioLearningService.retainedBytes(evidence),
                    isValid: {
                        approval.isValid && PrivateProfileStorage.isReadable(profile) && PrivateProfileStorage.acceptsNewWork &&
                            SettingsStore.shared.automaticDictionaryLearningEnabled
                    }, didPersist: { [weak self] audio in
                        guard approval.isValid, !audio.wasAlreadyPresent else { return }
                        // A known spelling can gain a new recording later. Keep the
                        // committed sample's ownership and date, and the field's warning.
                        var updated = audio
                        updated.protectedSpelling = receipt.protectedSpelling
                        approval.saved = updated
                        self?.overlay.updateSavedCorrection(updated)
                    }, prepare: { evidence })
                if !admitted { self.skipped("audio_unavailable") }
            }
            Self.archiveCommittedCorrection(candidate, receipt: receipt, pendingArchive: pendingArchive, archiveWasRequested: archiveWasRequested) { warning in
                self.overlay.setArchiveWarning(warning, receiptID: receipt.id)
            }
        } else {
            // A genuine save failure is visible, never converted into an Add request.
            var fallback = candidate
            fallback.trainingExample = pendingArchive?.example ?? candidate.trainingExample
            self.overlay.show(candidate: fallback) { _ in }
        }
    }

    private func evidence(for context: DictionaryLearningCorrectionContext) -> DictionaryLearningAudioEvidence? {
        guard let originalRange = Range(context.selectedUTF16Range, in: context.deliveredTextBeforeEdit),
              let heard = DictionaryCorrectionEditPolicy.acousticSpelling(String(context.deliveredTextBeforeEdit[originalRange])) else { return nil }
        guard
              let resolved = try? DictionaryLearningAlignmentResolver.resolve(recording: context.recording,
                deliveredTextBeforeEdit: context.deliveredTextBeforeEdit,
                selectedUTF16Range: context.selectedUTF16Range,
                observedText: heard) else { return nil }
        let rawText = context.recording.alignment.words[resolved.sourceWordRange].map(\.text).joined(separator: " ")
        guard let observed = DictionaryCorrectionEditPolicy.acousticSpelling(rawText) else { return nil }
        return DictionaryLearningAudioEvidence(recordingID: resolved.recordingID,
            modelKey: resolved.modelKey,
            observedText: observed, sourceWordRange: resolved.sourceWordRange, sourceSampleRange: resolved.sourceSampleRange,
            focalSampleRange: resolved.focalSampleRange, samples: resolved.samples, featureFrames: resolved.featureFrames)
    }

    /// Called only from successful automatic commit receipts, after the rejection branch has exited.
    @discardableResult static func archiveCommittedCorrection(_ candidate: AutomaticDictionaryCorrectionCandidate,
        receipt: DictionaryAudioLearningService.SavedCorrection,
        coordinator: DictionaryCorrectionArchiveSaveCoordinator? = nil,
        pendingArchive: DictionaryCorrectionArchiveSaveCoordinator.PendingExample? = nil,
        archiveWasRequested: Bool = false,
        archive: (@Sendable (DictionaryCorrectionExample) async throws -> Void)? = nil,
        completion: @escaping @MainActor (String?) -> Void = { _ in }) -> Bool {
        guard candidate.negativeCorrection == nil, receipt.isCurrent,
              receipt.correctedText == candidate.correctedText else { return false }
        let owner = coordinator ?? .shared
        let accepted: Bool
        if let pendingArchive { accepted = owner.acceptHeld(pendingArchive, archive: archive, completion: completion) }
        else if let example = candidate.trainingExample { accepted = owner.accept(example, archive: archive, completion: completion) }
        else {
            if archiveWasRequested { completion(AppLocalization.text("The correction is saved, but its audio example could not be stored.")) }
            return false
        }
        if !accepted { completion(AppLocalization.text("The correction is saved, but its audio example could not be stored.")) }
        return accepted
    }

    private func revoke(_ approval: CorrectionApproval) {
        guard approval.isValid else { return }
        approval.isValid = false
        self.pendingSaves.removeAll { $0.id == approval.id }
        let learning = self.learning
        learning.discardPendingEvidence(approval.id)
        self.overlay.withdrawSavedCorrection(approval.id)
        self.overlay.withdrawSuggestion(approval.id)
        guard let receipt = approval.saved else { return }
        self.correctionRevocations[approval.id] = Task { @MainActor [weak self] in
            defer { self?.correctionRevocations.removeValue(forKey: approval.id) }
            do { _ = try await learning.undoSavedCorrection(receipt) }
            catch { DebugLogger.shared.warning("Previous correction could not be retracted", source: "DictionaryLearning") }
        }
    }

    private func propagateAcceptedCorrections() {
        guard SettingsStore.shared.automaticDictionaryLearningEnabled,
              PrivateProfileStorage.isReadable(self.profile), PrivateProfileStorage.acceptsNewWork,
              self.selectionSettlingTask == nil, !self.isClosing,
              var session = self.session, session.pendingCorrection == nil, session.pendingRepeat == nil, !session.field.hasLeft,
              session.insertedRange.length > 0 else { return }
        // Both AX attributes may lag together. A key or click since this
        // snapshot invalidates the permission to replace even if AX agrees.
        guard session.repeats.hasWaiting else { return }
        guard self.secondsSinceLastInput >= 0.35 else {
            self.waitForStableField()
            return
        }
        let protected = session.dictionaryReplacements.compactMap { hit -> NSRange? in
            guard let range = session.textMap.currentRange(forOriginal: hit.range) else { return nil }
            var current = hit
            current.location = range.location
            current.length = range.length
            guard current.isValid(in: session.textMap.text) else { return nil }
            return NSRange(location: session.insertedRange.location + range.location, length: range.length)
        }
        let next = session.repeats.next(in: session.lastValue,
            scope: session.insertedRange,
            selection: session.lastSelection,
            protectedRanges: protected,
            map: session.textMap,
            hasExactCaret: session.hasExactCaret)
        self.session = session
        guard let next, let id = session.repeats.dispatchedID else { return }
        let pending = PendingRepeat(id: id,
            plan: next.plan,
            scope: next.plan.ranges.dropFirst().reduce(next.plan.ranges[0], NSUnionRange),
            selectionBefore: session.lastSelection,
            selectionAfter: next.selection)
        session.pendingRepeat = pending
        self.session = session
        self.dispatch(pending, session: session)
    }

    /// Puts back every repeated place that still holds our word, whatever else was typed since.
    /// `done` tells whether no place had to be left as it is.
    private func undoRepeats(_ approval: CorrectionApproval, attempts: Int = 12, done: @escaping (Bool) -> Void = { _ in }) {
        guard !approval.repeats.isEmpty else { return done(true) }
        guard PrivateProfileStorage.isReadable(self.profile), PrivateProfileStorage.acceptsNewWork else { return done(false) }
        // The click on Undo is itself recent input, and one write at a time may change the field.
        guard self.secondsSinceLastInput >= 0.35,
              self.session?.pendingRepeat == nil, self.session?.pendingCorrection == nil else {
            return self.retryUndo(approval, attempts: attempts, done: done)
        }
        guard var session = self.session, let places = self.places(of: approval, in: session) else {
            return self.undoLeftRepeats(approval, done: done)
        }
        let undo = DictionaryCorrectionReplacementPlan.undoing(places, in: session.lastValue)
        guard let plan = undo.plan else { return self.undoEnded(approval, isComplete: undo.isComplete, done: done) }
        guard let selection = plan.mappedRange(session.lastSelection) ?? (session.hasExactCaret ? nil : session.lastSelection) else {
            return self.retryUndo(approval, attempts: attempts, done: done)
        }
        let pending = PendingRepeat(id: approval.id,
            plan: plan,
            scope: plan.ranges.dropFirst().reduce(plan.ranges[0], NSUnionRange),
            selectionBefore: session.lastSelection,
            selectionAfter: selection,
            isUndo: true)
        self.pendingUndo = PendingUndo(approval: approval, attempts: attempts, isComplete: undo.isComplete, done: done)
        session.pendingRepeat = pending
        self.session = session
        self.dispatch(pending, session: session)
    }

    private func retryUndo(_ approval: CorrectionApproval, attempts: Int, done: @escaping (Bool) -> Void) {
        guard attempts > 1 else { return self.undoEnded(approval, isComplete: nil, done: done) }
        self.undoDelays[approval.id]?.cancel()
        self.undoDelays[approval.id] = self.schedule(.milliseconds(350)) { [weak self] in
            self?.undoDelays[approval.id] = nil
            self?.undoRepeats(approval, attempts: attempts - 1, done: done)
        }
    }

    /// nil: the field could not be read or written, so the places wait for another click. Otherwise every place
    /// was put back or now holds the person's own text, and a second click has nothing more to do.
    private func undoEnded(_ approval: CorrectionApproval, isComplete: Bool?, done: (Bool) -> Void) {
        if isComplete != nil { approval.repeats = [] }
        if isComplete != true { self.skipped(isComplete == nil ? "undo_unavailable" : "undo_incomplete") }
        done(isComplete == true)
    }

    /// Where the places are in the text of the watched field, or nil when that is another field.
    private func places(of approval: CorrectionApproval, in session: ObservationSession) -> [DictionaryCorrectionPlace]? {
        if let left = approval.left {
            guard left.pid == session.pid, CFEqual(left.element, session.element) else { return nil }
            return DictionaryCorrectionPlace.follow(approval.repeats, from: left.value, to: session.lastValue)
        }
        guard let owner = ([session] + session.earlier).first(where: { $0.approvals.contains { $0 === approval } }) else { return nil }
        return approval.repeats.map { place in
            var place = place
            let range = owner.textMap.currentRange(forOriginal: place.range)
            place.range = range.map { .init(location: owner.insertedRange.location + $0.location, length: $0.length) } ?? .init(location: NSNotFound, length: 0)
            return place
        }
    }

    /// The watch of this field is over. Read it afresh and write once, without watching it again.
    private func undoLeftRepeats(_ approval: CorrectionApproval, done: @escaping (Bool) -> Void) {
        guard let left = approval.left else { return self.undoEnded(approval, isComplete: nil, done: done) }
        let places = approval.repeats
        if let editor = self.editor {
            let result = DictionaryCorrectionReplacementPlan.undoLeft(places, value: left.value, hasExactCaret: left.hasExactCaret, read: editor.snapshot, write: { editor.replace($0, selection: $2) ? .sent : .refused })
            return self.undoEnded(approval, isComplete: result, done: done)
        }
        let element = left.element, pid = left.pid, profile = self.profile, value = left.value, hasExactCaret = left.hasExactCaret
        Self.accessibilityProbeQueue.async { [weak self] in
            let lease = DictionaryCorrectionLease()
            let result = DictionaryCorrectionReplacementPlan.undoLeft(places,
                value: value,
                hasExactCaret: hasExactCaret,
                read: { Self.readSnapshot(element: element, pid: pid) },
                write: { plan, before, after in
                    let pending = PendingRepeat(id: UUID(),
                        plan: plan,
                        scope: plan.ranges.dropFirst().reduce(plan.ranges[0], NSUnionRange),
                        selectionBefore: before,
                        selectionAfter: after)
                    return Self.write(pending, target: element, pid: pid, profile: profile, lease: lease)
                },
                pause: { usleep(25_000) })
            DispatchQueue.main.async { self?.undoEnded(approval, isComplete: result, done: done) }
        }
    }

    /// The field did not confirm a write. Go on watching, but do not write into this dictation again.
    private func repeatFailed(_ pending: PendingRepeat) {
        self.repeatVerificationTask?.cancel()
        self.repeatVerificationTask = nil
        self.session?.pendingRepeat = nil
        self.session?.lateRepeat = pending
        if let undo = self.pendingUndo {
            self.pendingUndo = nil
            return self.undoEnded(undo.approval, isComplete: nil, done: undo.done)
        }
        self.skipped("repeats_unconfirmed")
        self.session?.repeats.stop()
        self.session?.approvals.first { $0.id == pending.id }?.failedRepeat = true
        self.overlay.setRepeatWarning(true, receiptID: pending.id)
    }

    /// The next dictation ends the watch. The window tells which words were not replaced everywhere by then.
    private func warnAboutOtherPlaces() {
        guard let session = self.session else { return }
        var missing = Set(session.repeats.waiting(in: session.textMap))
        if let pending = session.pendingRepeat, !pending.isUndo { missing.insert(pending.id) }
        for approval in session.approvals where approval.isValid && missing.contains(approval.id) {
            approval.failedRepeat = true
            self.overlay.setRepeatWarning(true, receiptID: approval.id)
        }
    }

    /// Nothing reached the field: the person or the program changed it first.
    private func repeatUnsent(_ pending: PendingRepeat) {
        self.session?.pendingRepeat = nil
        if let undo = self.pendingUndo {
            self.pendingUndo = nil
            return self.retryUndo(undo.approval, attempts: undo.attempts, done: undo.done)
        }
        self.session?.repeats.keepWaiting()
        self.skipped("repeats_waiting")
        // Only the write itself finds a caret inside a word there. The attempts must last until it has moved.
        if self.session?.isRich == true { self.waitForStableField(.seconds(2)) }
    }

    private func dispatch(_ pending: PendingRepeat, session: ObservationSession) {
        let plan = pending.plan
        if let editor = self.editor {
            let snapshot = editor.snapshot()
            guard plan.isCurrent(in: snapshot.value), snapshot.focused, !snapshot.secure,
                  snapshot.selection == pending.selectionBefore else { return self.repeatUnsent(pending) }
            if let outcome = editor.type(plan, before: pending.selectionBefore) { return self.finish(pending, outcome) }
            _ = editor.replace(plan, selection: pending.selectionAfter)
            self.observe(editor.snapshot())
            if self.session?.pendingRepeat?.id == pending.id { self.verifyRepeat(pending.id) }
            return
        }
        let generation = self.observationID, profile = self.profile
        let target = session.element, pid = session.pid
        let lease = self.lease
        Self.accessibilityProbeQueue.async { [weak self] in
            let outcome = Self.write(pending, target: target, pid: pid, profile: profile, lease: lease)
            DispatchQueue.main.async {
                guard let self, self.observationID == generation, self.session?.pendingRepeat?.id == pending.id else { return }
                self.finish(pending, outcome)
            }
        }
    }

    private func finish(_ pending: PendingRepeat, _ outcome: DictionaryCorrectionWrite) {
        switch outcome {
        case .unsent: return self.repeatUnsent(pending)
        case .refused: return self.repeatFailed(pending)
        case .sent: break
        case let .partial(plan): self.session?.pendingRepeat = pending.limited(to: plan)
        }
        if let editor = self.editor { self.observe(editor.snapshot()) } else { self.requestSnapshot() }
        if self.session?.pendingRepeat?.id == pending.id { self.verifyRepeat(pending.id) }
    }

    private nonisolated static func write(_ pending: PendingRepeat, target: AXUIElement, pid: pid_t,
                                          profile: PrivateProfileSnapshot, lease: DictionaryCorrectionLease) -> DictionaryCorrectionWrite {
        var selected = DarwinBoolean(false), value = DarwinBoolean(false)
        let canSelect = AXUIElementIsAttributeSettable(target, kAXSelectedTextAttribute as CFString, &selected) == .success && selected.boolValue
        let canSet = AXUIElementIsAttributeSettable(target, kAXValueAttribute as CFString, &value) == .success && value.boolValue
        // Chromium accepts AXSelectedText and changes nothing. Its plain fields take a whole value. A rich
        // editor would lose its formatting that way: there each word is typed over.
        let canWrite = {
            lease.active && PrivateProfileStorage.isReadable(profile) && PrivateProfileStorage.acceptsNewWork &&
                PasteVerifier.secondsSinceLastUserInput() >= 0.35
        }
        let read = { self.readSnapshot(element: target, pid: pid) }
        let web = self.webField(target)
        if web == .unknown { return .unsent }
        if web == .rich {
            // A frozen program must not hold the next dictation.
            AXUIElementSetMessagingTimeout(target, 0.2)
            defer { AXUIElementSetMessagingTimeout(target, 1) }
            return pending.plan.typeOnce(before: pending.selectionBefore, field: .init(element: target, pid: pid, canWrite: canWrite, read: read))
        }
        return pending.plan.writeOnce(scope: pending.scope,
            before: pending.selectionBefore,
            after: pending.selectionAfter,
            access: (canSelect && web == .none, canSet),
            canWrite: canWrite,
            read: read,
            select: { self.setSelectedRange($0, of: target) },
            send: { text, selected in
                let attribute = selected ? kAXSelectedTextAttribute : kAXValueAttribute
                return AXUIElementSetAttributeValue(target, attribute as CFString, text as CFString) == .success
            },
            pause: { usleep(100_000) })
    }

    private func commitRepeat(_ pending: PendingRepeat, to session: inout ObservationSession) -> Bool {
        let plan = pending.plan
        var places: [DictionaryCorrectionPlace] = []
        for (edit, replacement) in zip(plan.ranges, plan.replacements).reversed() {
            let length = replacement.utf16.count
            if edit.location >= session.insertedRange.location, NSMaxRange(edit) <= NSMaxRange(session.insertedRange) {
                let local = NSRange(location: edit.location - session.insertedRange.location, length: edit.length)
                if let origin = session.textMap.originalRange(for: local) {
                    let dictated = (session.textMap.originalText as NSString).substring(with: origin)
                    places.append(.init(range: origin, written: replacement, dictated: dictated))
                }
                guard session.textMap.replace(range: local, replacement: replacement) else { return false }
                session.insertedRange.length += length - edit.length
            } else {
                // Undo can also reach the text of an earlier dictation in this field.
                guard let moved = DictionaryCorrectionReplacementPlan.project(session.insertedRange, replacing: edit, withLength: length) else { return false }
                session.insertedRange = moved
            }
            session.projectOthers(edit, length: length)
        }
        session.lastValue = plan.text
        if pending.isUndo {
            if let undo = self.pendingUndo {
                self.pendingUndo = nil
                if pending.isPartial {
                    self.retryUndo(undo.approval, attempts: undo.attempts, done: undo.done)
                } else {
                    self.undoEnded(undo.approval, isComplete: undo.isComplete, done: undo.done)
                }
            }
        } else if let approval = session.approvals.first(where: { $0.id == pending.id }) {
            approval.repeats = places
            approval.failedRepeat = pending.isPartial
            self.overlay.setRepeated(receiptID: pending.id)
            self.overlay.setRepeatWarning(pending.isPartial, receiptID: pending.id)
            if pending.isPartial { session.repeats.stop() }
        }
        DebugLogger.shared.info("DICTIONARY_CORRECTION repeats_verified count=\(plan.ranges.count)", source: "DictionaryLearning")
        return true
    }

    /// True when the field differs less from our write than from the text before it.
    private static func isWritten(_ pending: PendingRepeat, in value: String, before: String) -> Bool {
        func size(from text: String) -> Int {
            AutomaticDictionaryCorrectionDetector.textChange(before: text, after: value).map { $0.oldRange.length + $0.newRange.length } ?? 0
        }
        return size(from: pending.plan.text) < size(from: before)
    }

    /// Follows a field that changed its text while our write was on the way. It teaches nothing.
    private func absorb(_ value: String, after pending: PendingRepeat, into session: inout ObservationSession) -> Bool {
        typealias Detector = AutomaticDictionaryCorrectionDetector
        if Self.isWritten(pending, in: value, before: session.lastValue) {
            guard self.commitRepeat(pending, to: &session) else { return false }
        }
        guard let change = Detector.textChange(before: session.lastValue, after: value) else { return true }
        let scope = session.insertedRange, delta = change.newRange.length - change.oldRange.length
        if let shifted = DictionaryCorrectionTiming.shiftedInsertion(scope, for: change) {
            session.insertedRange = shifted
        } else {
            // A change across the edge of the dictation leaves no certain place for it.
            guard change.oldRange.location >= scope.location, NSMaxRange(change.oldRange) <= NSMaxRange(scope) else { return false }
            let local = NSRange(location: change.oldRange.location - scope.location, length: change.oldRange.length)
            guard session.textMap.replace(range: local, replacement: (value as NSString).substring(with: change.newRange), isTyped: true) else { return false }
            session.insertedRange.length += delta
        }
        session.projectOthers(change.oldRange, length: change.newRange.length)
        session.lastValue = value
        return true
    }

    private func verifyRepeat(_ id: UUID, remaining: Int = 16) {
        self.repeatVerificationTask?.cancel()
        self.repeatVerificationTask = self.schedule(.milliseconds(25)) { [weak self] in
            guard let self, self.session?.pendingRepeat?.id == id else { return }
            if let editor = self.editor { self.observe(editor.snapshot()) } else { self.requestSnapshot() }
            guard self.session?.pendingRepeat?.id == id else { return }
            // No second write: a field can acknowledge the single dispatch even later.
            if remaining > 1 { self.verifyRepeat(id, remaining: remaining - 1) } else if let pending = self.session?.pendingRepeat { self.repeatFailed(pending) }
        }
    }

    nonisolated static func setSelectedRange(_ range: NSRange, of element: AXUIElement) -> Bool {
        var value = CFRange(location: range.location, length: range.length)
        guard let encoded = AXValueCreate(.cfRange, &value) else { return false }
        return AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, encoded) == .success
    }

    private nonisolated static func stringValue(of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value)
        guard result == .success else { return nil }
        return value as? String
    }

    private nonisolated static func isSecureTextInput(_ element: AXUIElement) -> Bool {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &value)
        guard result == .success, let subrole = value as? String else { return false }
        return subrole == (kAXSecureTextFieldSubrole as String) || subrole.localizedCaseInsensitiveContains("secure")
    }

    private nonisolated static func selectedRange(of element: AXUIElement) -> NSRange? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value)
        guard result == .success,
              let value,
              CFGetTypeID(value) == AXValueGetTypeID()
        else {
            return nil
        }

        var range = CFRange()
        guard AXValueGetValue(unsafeBitCast(value, to: AXValue.self), .cfRange, &range),
              range.location != kCFNotFound,
              range.location >= 0,
              range.length >= 0
        else {
            return nil
        }
        return NSRange(location: range.location, length: range.length)
    }

    private nonisolated static func focusedElementAndPID() -> (element: AXUIElement, pid: pid_t)? {
        let systemWideElement = AXUIElementCreateSystemWide()
        var focusedElement: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(
            systemWideElement,
            kAXFocusedUIElementAttribute as CFString,
            &focusedElement
        )
        guard result == .success,
              let focusedElement,
              CFGetTypeID(focusedElement) == AXUIElementGetTypeID()
        else {
            return nil
        }

        let element = unsafeBitCast(focusedElement, to: AXUIElement.self)
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        return pid > 0 ? (element, pid) : nil
    }

    private func stopObservation(_ reason: String) {
        if self.session != nil {
            self.endReason = reason
            DebugLogger.shared.info("DICTIONARY_CORRECTION observer_ended reason=\(reason)", source: "DictionaryLearning")
        }
        self.leaveRepeats()
        self.isClosing = false
        self.silence?.cancel()
        self.silence = nil
        self.lease.end()
        self.lease = DictionaryCorrectionLease()
        self.observationID = UUID()
        self.reading = false
        self.readAgain = false
        self.pendingValueEvent = false
        self.polling?.cancel()
        self.polling = nil
        self.echoSettlingTask?.cancel()
        self.echoSettlingTask = nil
        self.selectionSettlingTask?.cancel()
        self.selectionSettlingTask = nil
        self.evidenceExpiry?.cancel()
        self.evidenceExpiry = nil
        self.repeatVerificationTask?.cancel()
        self.repeatVerificationTask = nil
        if let recording = self.session?.learningRecording {
            DictionaryVoiceSpellingLearner.shared.cancel(recordingID: recording.id)
        }
        self.verificationTask?.cancel()
        self.verificationTask = nil
        self.timeoutTask?.cancel()
        self.timeoutTask = nil
        self.debounceTask?.cancel()
        self.debounceTask = nil
        self.removeObserver()
        self.session = nil
    }

    /// An open notice can still put its places back after the watch.
    private func leaveRepeats() {
        guard let session = self.session else { return }
        for approval in ([session] + session.earlier).flatMap(\.approvals) where !approval.repeats.isEmpty {
            guard let places = self.places(of: approval, in: session) else { continue }
            approval.repeats = places
            approval.left = (session.element, session.pid, session.lastValue, session.hasExactCaret)
        }
        if let undo = self.pendingUndo {
            self.pendingUndo = nil
            self.retryUndo(undo.approval, attempts: undo.attempts, done: undo.done)
        }
    }

    private func removeObserver() {
        guard let observer = self.observer else { return }
        self.observer = nil
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        guard let session = self.session else { return }
        let element = session.element, application = session.applicationElement
        // A program that hangs would hold the main thread here.
        Self.accessibilityProbeQueue.async {
            AXObserverRemoveNotification(observer, element, kAXValueChangedNotification as CFString)
            if session.observesSelectionChanges {
                AXObserverRemoveNotification(observer, element, kAXSelectedTextChangedNotification as CFString)
            }
            if session.observesFocusChanges {
                AXObserverRemoveNotification(observer, application, kAXFocusedUIElementChangedNotification as CFString)
            }
        }
    }
}

private let automaticDictionaryAXObserverCallback: AXObserverCallback = { _, _, notification, context in
    guard let context else { return }

    let tracker = Unmanaged<AutomaticDictionaryCorrectionTracker>.fromOpaque(context).takeUnretainedValue()
    let valueChanged = notification as String == kAXValueChangedNotification
    Task { @MainActor in tracker.requestSnapshot(valueChanged: valueChanged) }
}
