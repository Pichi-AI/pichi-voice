#if arch(arm64)
import FluidAudio
#endif
import CryptoKit
import Foundation

/// Existing correction UI owns approval. This service owns only the optional background evidence.
@MainActor
final class DictionaryAudioLearningService {
    static var shared: DictionaryAudioLearningService {
        PrivateProfileObjectCache.value(key: "DictionaryAudioLearningService") {
            DictionaryAudioLearningService(prepareSavedPronunciations: { modelKey in
                let asr = AppServices.shared.asr
                guard asr.activeExclusiveActivity == nil, asr.isAsrReady,
                      asr.fileTranscriptionProvider.pronunciationProfileModelKey == modelKey else { return }
                asr.prepareSavedPronunciations()
            })
        }
    }
    enum TargetPublication { case rejected, unchanged, created }
    typealias Extractor = @Sendable (DictionaryLearningAudioEvidence) async throws -> PronunciationEnrollmentCapture

    /// Ownership receipt for one committed correction, without retaining its PCM.
    struct SavedCorrection: Identifiable {
        let id: UUID
        let entry: SettingsStore.CustomDictionaryEntry
        let heardText: String
        let correctedText: String
        let profile: PrivateProfileSnapshot
        let createdEntry: Bool
        var wasAlreadyPresent = false
        /// False is an explicitly word-only save, never a claim of persisted audio.
        var audioWasSaved = true
        var addedTrigger: String?
        var protectedSpelling = false
        /// History prepares the acoustic model after queuing the approved fragment.
        var historyRequestID: UUID? = nil
        /// Only a fresh edit of an existing term can own a sample without owning a spelling.
        private(set) var acousticEdit: HistoryEdit? = nil
        /// A transferred spelling and a later clip can share ownership with different deadlines.
        private(set) var savedAt = Date()
        /// A later save of the same speech can reuse both the ID and the word. Copies of one receipt share this.
        private(set) var ownership = Ownership()

        var isCurrent: Bool {
            PrivateProfileStorage.isReadable(self.profile) && PrivateProfileStorage.acceptsNewWork
        }
    }

    /// Ends on Undo, manual removal or replacement, including reuse after eviction.
    @MainActor final class Ownership {
        var ended = false
    }

    private struct Request {
        let admission: UInt64
        let entry: SettingsStore.CustomDictionaryEntry
        let evidenceID: UUID
        let acousticEdit: HistoryEdit?
        let prepare: @MainActor () async throws -> DictionaryLearningAudioEvidence?
        let isValid: @MainActor () -> Bool
        let isCurrentBeforePreparation: @MainActor () -> Bool
        let isCurrentForPersistence: @MainActor () -> Bool
        let isPublished: @MainActor () -> Bool
        let publishTarget: (@MainActor () -> TargetPublication)?
        let didPublishTarget: (@MainActor () -> Void)?
        let didPersist: (@MainActor (SavedCorrection) -> Void)?
        let didFail: (@MainActor () -> Void)?
        let explicitHistory: Bool
        let expiresAt: Date
        let pronunciationGeneration: String
        let retainedEvidenceBytes: Int

        func sampleID(for modelKey: String) -> UUID {
            // Automatic corrections already own an undo receipt under their event ID.
            self.explicitHistory ? HistoryDictionaryAudioLearningService.sampleID(for: self.evidenceID, modelKey: modelKey) : self.evidenceID
        }
    }

    /// Only pre-delete approvals for this exact spoken occurrence are revoked.
    /// Later deliberate corrections may admit it again; pending work never survives restart.
    private struct RemovedOccurrence {
        let entryID: UUID
        let modelKey: String
        let recordingID: UUID
        let focalRange: Range<Int>
        let throughAdmission: UInt64
    }

    private let store: PronunciationDictionaryStore
    private let settings: SettingsStore
    private let textRejections: DictionaryTextRejectionStore?
    var learningEnabled: Bool { !self.retired && self.settings.automaticDictionaryLearningEnabled }
    var dictionaryEntries: [SettingsStore.CustomDictionaryEntry] { self.settings.customDictionaryEntries }
    private let extract: Extractor
    private let prepareSavedPronunciations: @MainActor (String) -> Void
    private let lifetime: TimeInterval
    private static let ownershipLifetime: TimeInterval = 600
    private let ownershipNow: @MainActor () -> Date
    private let canProcess: @MainActor () -> Bool
    private let canProcessHistory: @MainActor () -> Bool
    private let isCurrent: @MainActor (SettingsStore.CustomDictionaryEntry) -> Bool
    private var queue: [Request] = []
    private var admission: UInt64 = 0
    private var removedOccurrences: [RemovedOccurrence] = []
    private var task: Task<Void, Never>?
    private var expiryTask: Task<Void, Never>?
    private var retired = false
    private var foregroundAdmissions = 0
    private var activeRequest: Request?
    /// The sample whose replacement is being written. Undo waits, so it never decides on a half-made change.
    private var replacingSample: UUID?
    // A committed edit may be reversed between publication and the store returning its receipt.
    private var publishingEdit: HistoryEdit?
    private struct Occurrence: Hashable {
        let recordingID: UUID
        let modelKey: String
        let words: Range<Int>
        let samples: Range<Int>
    }
    private var recentCorrections: [Occurrence: SavedCorrection] = [:]
    private var acousticApprovals: [UUID: SavedCorrection] = [:]
    // The latest correction of a word range can change while an older clip still has a live Undo.
    // The logical ID can be learned again after eviction. Don't extend the lifetime of its receipt.
    private let sampleOwners = NSMapTable<NSUUID, Ownership>.strongToWeakObjects()
    private var createdEntries: [UUID: (entry: SettingsStore.CustomDictionaryEntry, savedAt: Date)] = [:]
    private struct WordSave {
        let receipt: SavedCorrection
        var expected: SettingsStore.CustomDictionaryEntry
        var savedAt: Date { self.receipt.savedAt }
        let history: HistoryEdit?
        var entry: SettingsStore.CustomDictionaryEntry { self.receipt.entry }
    }
    private var wordOnlyCorrections: [UUID: WordSave] = [:]
    private var observations: [UUID: SpellingObservation] = [:]
    // Another history edit may confirm the very same spelling without adding
    // a trigger. Keep its approval only for the lifetime of the originating save.
    private struct Confirmation {
        let edit: HistoryEdit
        let ownership = Ownership()
    }
    private var confirmations: [UUID: [UUID: Confirmation]] = [:]
    // An earlier retraction must leave ownership intact until a second
    // already queued retraction can dispose of its own audio.
    private var pendingRetractions = Set<UUID>()
    private var historyEdits: [@MainActor () async -> Void] = []
    private var historyTask: Task<Void, Never>?
    private var editedEntries: [UUID: SettingsStore.CustomDictionaryEntry] = [:]
    private var undoTasks: [UUID: Task<UndoOutcome, Error>] = [:]
    private let profile = PrivateProfileStorage.current
    var pendingCount: Int {
        self.queue.count
    }

    init(
        store: PronunciationDictionaryStore = .shared,
        settings: SettingsStore? = nil,
        textRejections: DictionaryTextRejectionStore? = nil,
        lifetime: TimeInterval = 120,
        ownershipNow: @escaping @MainActor () -> Date = { Date() },
        prepareSavedPronunciations: @escaping @MainActor (String) -> Void = { _ in },
        extract: @escaping Extractor = { evidence in
            try await AppServices.shared.asr.originalAudioEnrollment(evidence)
        },
        canProcess: @escaping @MainActor () -> Bool = {
            DictionaryMatcherExperiment.sharedFeaturesEnabled && SettingsStore.shared.automaticDictionaryLearningEnabled && AppServices.shared.asr.activeExclusiveActivity == nil
        },
        canProcessHistory: @escaping @MainActor () -> Bool = {
            DictionaryMatcherExperiment.sharedFeaturesEnabled && AppServices.shared.asr.activeExclusiveActivity == nil
        },
        isCurrent: (@MainActor (SettingsStore.CustomDictionaryEntry) -> Bool)? = nil
    ) {
        self.store = store
        self.settings = settings ?? .shared
        self.textRejections = textRejections
        self.lifetime = min(120, max(0, lifetime))
        self.ownershipNow = ownershipNow
        self.extract = extract
        self.prepareSavedPronunciations = prepareSavedPronunciations
        self.canProcess = canProcess
        self.canProcessHistory = canProcessHistory
        self.isCurrent = isCurrent ?? { [settings = self.settings] entry in
            DictionaryMatcherExperiment.sharedFeaturesEnabled &&
                Self.entryStillEligible(entry, entries: settings.customDictionaryEntries, allowMissing: false)
        }
    }

    /// Cancel encoder work immediately when audio activity starts. Retry the same bounded request when it ends.
    func cancelForRecording() {
        self.task?.cancel()
    }

    func activityDidEnd() {
        self.drain()
    }

    /// A user removing one saved example must not have that same event retried.
    func discardPendingEvidence(_ evidenceID: UUID, entryID: UUID? = nil) {
        func matches(_ request: Request) -> Bool {
            request.evidenceID == evidenceID && (entryID == nil || request.entry.id == entryID)
        }
        self.queue.removeAll { matches($0) }
        if let active = self.activeRequest, matches(active) {
            self.activeRequest = nil
            self.task?.cancel()
        }
        self.scheduleExpiry()
        self.drain()
    }

    /// Deleting a sample from the dictionary explicitly keeps its word.
    func preserveDictionaryEntry(_ id: UUID) { self.createdEntries.removeValue(forKey: id) }

    /// Join background learning before changing the user's chosen references.
    /// A failed/cancelled delete leaves queued work and Undo ownership intact.
    func removeSavedSample(_ capture: PronunciationEnrollmentCapture, dictionaryEntryID: UUID, expectedProfileLabel: String) async throws {
        try Task.checkCancellation()
        guard !self.retired, PrivateProfileStorage.isReadable(self.profile), PrivateProfileStorage.acceptsNewWork else {
            throw PronunciationDictionaryStoreError.staleEvidence
        }
        await self.pauseForForegroundAdmission()
        defer { self.resumeAfterForegroundAdmission() }
        try Task.checkCancellation()
        guard !self.retired, PrivateProfileStorage.isReadable(self.profile), PrivateProfileStorage.acceptsNewWork else {
            throw PronunciationDictionaryStoreError.staleEvidence
        }
        try await self.store.removeSavedSample(capture, dictionaryEntryID: dictionaryEntryID, expectedProfileLabel: expectedProfileLabel)
        // The commit is complete. Revoke the old event and duplicate approvals
        // of its occurrence without discarding another pending good pronunciation.
        if let evidenceID = capture.originalAudioID {
            self.endRemovedSample(evidenceID, entryID: dictionaryEntryID)
            self.queue.removeAll { $0.evidenceID == evidenceID || $0.sampleID(for: capture.modelKey) == evidenceID }
        }
        if let recordingID = capture.sourceRecordingID, let range = capture.sourceFocalRange {
            self.removedOccurrences.append(RemovedOccurrence(entryID: dictionaryEntryID, modelKey: capture.modelKey,
                recordingID: recordingID, focalRange: range, throughAdmission: self.admission))
        }
        self.pruneRemovedOccurrences()
        // Bounded even if the user removes many historical occurrences while a
        // deferred history request cannot yet resolve its recording. Overflow
        // conservatively retires old work for this word, never other words.
        if self.removedOccurrences.count > 128 {
            self.queue.removeAll { $0.entry.id == dictionaryEntryID }
            self.pruneRemovedOccurrences()
        }
        self.preserveDictionaryEntry(dictionaryEntryID)
        self.scheduleExpiry()
    }

    /// A move to another word is retired separately by finishReplacement, including its dictionary edits.
    private func endRemovedSample(_ id: UUID, entryID: UUID, replacing: Ownership? = nil) {
        guard let owner = self.sampleOwners.object(forKey: id as NSUUID), owner !== replacing else { return }
        owner.ended = true
        self.sampleOwners.removeObject(forKey: id as NSUUID)
        self.recentCorrections = self.recentCorrections.filter { $0.value.ownership !== owner }
        self.acousticApprovals = self.acousticApprovals.filter { $0.value.ownership !== owner }
        // A word saved before its audio shares the receipt. Keep its spelling in the dictionary,
        // but do not attach that receipt or its Undo rights to the next recording.
        if let word = self.wordOnlyCorrections[id], word.entry.id == entryID, word.receipt.ownership === owner {
            self.releaseWordSave(word.receipt, transferIfConfirmed: true)
        } else if let parent = self.confirmationOwner(of: id, ownership: owner) {
            // Removing the confirming sample first must prevent a later transfer to that same approval.
            self.confirmations[parent]?.removeValue(forKey: id)
        }
    }

    private func confirmationOwner(of id: UUID, ownership: Ownership) -> UUID? {
        self.confirmations.first { $0.value[id]?.ownership === ownership }?.key
    }

    /// Called only for a newly inserted, accepted sample. An idempotent replay leaves its owner intact.
    private func claimSample(_ id: UUID, request: Request, heardText: String, replacing previous: SavedCorrection?, at now: Date) -> SavedCorrection {
        // Retire an evicted save before looking up a pending word. A replay of the same ID
        // must not inherit the earlier save's trigger or share its Undo.
        self.endRemovedSample(id, entryID: request.entry.id, replacing: previous?.ownership)
        // Adding audio must not restart the lifetime of a spelling. A later
        // confirmation still owns its clip when the original spelling expires.
        let receipt: SavedCorrection
        let word = self.wordOnlyCorrections[id].flatMap {
            $0.entry == request.entry && now.timeIntervalSince($0.savedAt) < Self.ownershipLifetime ? $0 : nil
        }
        if let word, request.acousticEdit == nil {
            var saved = word.receipt
            saved.audioWasSaved = true
            receipt = saved
        } else {
            let parent = self.confirmations.first {
                guard $0.value[id] != nil, let word = self.wordOnlyCorrections[$0.key] else { return false }
                return word.entry.id == request.entry.id && now.timeIntervalSince(word.savedAt) < Self.ownershipLifetime
            }
            let edit = request.acousticEdit
            receipt = SavedCorrection(
                id: id,
                entry: request.entry,
                heardText: heardText,
                correctedText: request.entry.replacement,
                profile: self.profile,
                createdEntry: edit == nil && self.createdEntries[request.entry.id]?.entry == request.entry,
                historyRequestID: request.explicitHistory ? request.evidenceID : nil,
                acousticEdit: edit,
                savedAt: now,
                // A transferred confirmation shares the live Undo token, but
                // its audio never inherits or renews the earlier text rule.
                ownership: word?.receipt.ownership ?? parent?.value[id]?.ownership ?? Ownership()
            )
        }
        self.sampleOwners.setObject(receipt.ownership, forKey: id as NSUUID)
        return receipt
    }

    /// Keep history saves in edit order and warm the lexicons off the main actor, as for field edits.
    func enqueueHistoryEdit(_ save: @escaping @MainActor () async -> Void) -> Bool {
        guard self.learningEnabled, self.historyEdits.count < 32,
              PrivateProfileStorage.isReadable(self.profile), PrivateProfileStorage.acceptsNewWork else { return false }
        self.historyEdits.append(save)
        if self.historyTask == nil {
            self.historyTask = Task { @MainActor [weak self] in
                await Self.prepareSpellingLookup()
                guard let self else { return }
                defer { self.historyTask = nil }
                while !Task.isCancelled, !self.historyEdits.isEmpty {
                    await self.historyEdits.removeFirst()()
                    if !self.historyEdits.isEmpty { await Task.yield() }
                }
            }
        }
        return true
    }

    func enqueueRetraction(_ edit: HistoryEdit, action: @escaping @MainActor () async -> Void) {
        let publication = self.publishingEdit.flatMap {
            $0.approvalID == edit.approvalID && $0.sameOccurrence(as: edit) ? self.task : nil
        }
        guard publication != nil || self.ownsHistoryApproval(edit),
              self.pendingRetractions.insert(edit.approvalID).inserted else { return }
        let admitted = self.enqueueHistoryEdit { [weak self] in
            defer { self?.pendingRetractions.remove(edit.approvalID) }
            await publication?.value
            guard !Task.isCancelled, self?.ownsHistoryApproval(edit) == true else { return }
            await action()
        }
        if !admitted { self.pendingRetractions.remove(edit.approvalID) }
    }

    func finishHistoryEdits() async { await self.historyTask?.value }

    func publishHistoryTarget(_ entry: SettingsStore.CustomDictionaryEntry) -> TargetPublication {
        var entries = self.dictionaryEntries
        guard Self.entryStillEligible(entry, entries: entries, allowMissing: true) else { return .rejected }
        if entries.contains(where: { $0.id == entry.id }) { return .unchanged }
        entries.append(entry)
        self.settings.customDictionaryEntries = entries
        return self.dictionaryEntries.contains(entry) ? .created : .rejected
    }

    func supersedeHistoryEdit(_ edit: HistoryEdit) async throws -> SavedCorrection? {
        self.observations = self.observations.filter { $0.value.history?.sameOccurrence(as: edit) != true }
        guard let previous = self.historySave(edit, exactApproval: false, at: self.ownershipNow())?.history,
              previous.approvalID != edit.approvalID else { return nil }
        return try await self.retractHistoryApproval(previous)
    }

    private func historySave(_ edit: HistoryEdit, exactApproval: Bool = true,
                             at now: Date) -> (receipt: SavedCorrection, history: HistoryEdit)? {
        func matches(_ history: HistoryEdit) -> Bool {
            history.sameOccurrence(as: edit) && (!exactApproval || history.approvalID == edit.approvalID)
        }
        for (id, save) in self.wordOnlyCorrections where now.timeIntervalSince(save.savedAt) < Self.ownershipLifetime {
            if let history = save.history, matches(history) { return (save.receipt, history) }
            guard let (sample, confirmation) = self.confirmations[id]?.first(where: { matches($0.value.edit) }) else { continue }
            // The repeated approval owns its own audio and pending request only.
            // It cannot undo the first approval's trigger or remove its word.
            let receipt = SavedCorrection(id: sample,
                entry: save.entry,
                heardText: save.receipt.heardText,
                correctedText: save.receipt.correctedText,
                profile: save.receipt.profile,
                createdEntry: false,
                audioWasSaved: false,
                historyRequestID: confirmation.edit.requestID,
                savedAt: save.savedAt,
                ownership: confirmation.ownership)
            return (receipt, confirmation.edit)
        }
        // A decoder spelling is never the basis for a revised text rule. Only the
        // explicit retraction of this exact approval can use its acoustic receipt.
        guard exactApproval, let receipt = self.acousticApprovals[edit.approvalID],
              now.timeIntervalSince(receipt.savedAt) < Self.ownershipLifetime, let history = receipt.acousticEdit, matches(history),
              receipt.isCurrent, !receipt.ownership.ended else { return nil }
        return (receipt, history)
    }

    private static func remember<Key: Hashable>(_ save: SavedCorrection, at date: Date,
                                                for key: Key, in recent: inout [Key: SavedCorrection]) {
        recent = recent.filter { !$0.value.ownership.ended && date.timeIntervalSince($0.value.savedAt) < Self.ownershipLifetime }
        if recent[key] == nil, recent.count >= 128,
           let oldest = recent.min(by: { $0.value.savedAt < $1.value.savedAt })?.key {
            recent.removeValue(forKey: oldest)
        }
        recent[key] = save
    }

    private func replacement(for occurrence: Occurrence, movingTo entryID: UUID) -> SavedCorrection? {
        guard let save = self.recentCorrections[occurrence],
              !save.ownership.ended, save.entry.id != entryID,
              self.ownershipNow().timeIntervalSince(save.savedAt) < Self.ownershipLifetime else { return nil }
        return save
    }

    func ownsHistoryApproval(_ edit: HistoryEdit) -> Bool {
        self.historySave(edit, at: self.ownershipNow()) != nil
    }

    func retractHistoryApproval(_ edit: HistoryEdit) async throws -> SavedCorrection? {
        // Select the word or its independent audio and admit its retraction together.
        // Crossing the word deadline on the next actor turn must not strand a newer clip.
        let admittedAt = self.ownershipNow()
        guard self.learningEnabled, let previous = self.historySave(edit, at: admittedAt),
              !edit.isConfirmed(as: previous.receipt.correctedText),
              try await self.undoOutcome(previous.receipt, revisionAt: admittedAt) == .undone else { return nil }
        return previous.receipt
    }

    /// Explicit edits may approve a safe spelling even if their optional audio cannot be prepared.
    func saveCorrectionWithoutAudio(candidate: AutomaticDictionaryCorrectionCandidate, evidenceID: UUID,
                                    learnSpelling: Bool = false, history: HistoryEdit? = nil,
                                    isValid: @MainActor () -> Bool) -> SavedCorrection? {
        guard self.learningEnabled, candidate.negativeCorrection == nil, isValid(),
              PrivateProfileStorage.isReadable(self.profile), PrivateProfileStorage.acceptsNewWork else {
            DebugLogger.shared.info("DICTIONARY_CORRECTION save_skipped reason=inactive_or_stale", source: "DictionaryLearning")
            return nil
        }
        let ownershipDate = self.ownershipNow()
        self.wordOnlyCorrections = self.wordOnlyCorrections.filter { ownershipDate.timeIntervalSince($0.value.savedAt) < Self.ownershipLifetime }
        self.createdEntries = self.createdEntries.filter { ownershipDate.timeIntervalSince($0.value.savedAt) < Self.ownershipLifetime }
        self.observations = self.observations.filter { ownershipDate.timeIntervalSince($0.value.savedAt) < Self.ownershipLifetime }
        var entries = self.settings.customDictionaryEntries
        guard let target = Self.correctionTarget(heard: learnSpelling ? candidate.heardText : "",
            corrected: candidate.correctedText,
            entries: entries,
            repeated: { id in
                guard learnSpelling, let edit = SpellingObservation(candidate, targetID: id, history: history, savedAt: ownershipDate) else { return false }
                return edit.confirmed(by: self.observations, excluding: evidenceID)
            },
            rejections: self.textRejections) else {
            DebugLogger.shared.info("DICTIONARY_CORRECTION save_skipped reason=ambiguous_or_invalid_target", source: "DictionaryLearning")
            return nil
        }
        let entry = target.entry
        if learnSpelling, let reason = target.reason {
            DebugLogger.shared.info("DICTIONARY_CORRECTION trigger_skipped reason=\(reason)", source: "DictionaryLearning")
        }
        if let previous = self.wordOnlyCorrections[evidenceID] {
            guard previous.entry == entry, entries.contains(entry), previous.receipt.heardText == candidate.heardText,
                  previous.receipt.correctedText == candidate.correctedText else { return nil }
            return previous.receipt
        }
        if learnSpelling, target.reason == "protected_spelling", self.observations.count < 128 {
            self.observations[evidenceID] = SpellingObservation(candidate, targetID: entry.id, history: history, savedAt: ownershipDate)
        }
        // History's acoustic-only target still publishes after a successful extraction.
        if let history, target.addedTrigger == nil {
            if target.reason == nil,
               let owner = self.wordOnlyCorrections.values.first(where: {
                   $0.history != nil && $0.entry.id == entry.id &&
                       $0.receipt.addedTrigger?.caseInsensitiveCompare(candidate.heardText) == .orderedSame &&
                       $0.receipt.correctedText == candidate.correctedText
               }), owner.history?.approvalID != history.approvalID {
                self.confirmations = self.confirmations.filter { self.wordOnlyCorrections[$0.key] != nil }
                if self.confirmations[owner.receipt.id]?[evidenceID] == nil,
                   self.confirmations.values.reduce(0, { $0 + $1.count }) < 128 {
                    self.confirmations[owner.receipt.id, default: [:]][evidenceID] = Confirmation(edit: history)
                }
            }
            return nil
        }
        let retainedIDs = Set(self.wordOnlyCorrections.values.map { $0.entry.id })
        self.editedEntries = self.editedEntries.filter { retainedIDs.contains($0.key) }
        let created = target.previous == nil
        let changed = created || target.addedTrigger != nil
        if learnSpelling, !changed {
            return SavedCorrection(id: evidenceID,
                entry: entry,
                heardText: candidate.heardText,
                correctedText: candidate.correctedText,
                profile: self.profile,
                createdEntry: false,
                wasAlreadyPresent: true,
                audioWasSaved: false,
                protectedSpelling: target.reason != nil)
        }
        guard self.wordOnlyCorrections.count < 128, !created || self.createdEntries.count < 128 else {
            DebugLogger.shared.info("DICTIONARY_CORRECTION save_skipped reason=undo_capacity", source: "DictionaryLearning")
            return nil
        }
        if let previous = target.previous, let index = entries.firstIndex(of: previous) { entries[index] = entry } else { entries.append(entry) }
        if changed {
            self.settings.customDictionaryEntries = entries
            guard self.settings.customDictionaryEntries.contains(entry) else {
                DebugLogger.shared.info("DICTIONARY_CORRECTION save_skipped reason=write_unconfirmed", source: "DictionaryLearning")
                return nil
            }
            self.editedEntries[entry.id] = entry
        }
        if created {
            self.createdEntries[entry.id] = (entry, ownershipDate)
        } else if self.createdEntries[entry.id]?.entry == target.previous {
            // A separate word-only confirmation can renew Undo for the same bare
            // entry. Neither adding a spelling nor saving audio renews its creation.
            self.createdEntries[entry.id]?.entry = entry
            if !changed, !learnSpelling, entry.triggers.isEmpty {
                self.createdEntries[entry.id]?.savedAt = ownershipDate
            }
        }
        let receipt = SavedCorrection(id: evidenceID,
            entry: entry,
            heardText: candidate.heardText,
            correctedText: candidate.correctedText,
            profile: self.profile,
            createdEntry: self.createdEntries[entry.id]?.entry == entry,
            audioWasSaved: false,
            addedTrigger: target.addedTrigger,
            protectedSpelling: learnSpelling && target.reason != nil,
            historyRequestID: history?.requestID,
            savedAt: ownershipDate)
        self.wordOnlyCorrections[evidenceID] = WordSave(receipt: receipt, expected: entry, history: history)
        return receipt
    }

    enum UndoOutcome { case undone, unavailable, expired }

    /// Revert only this event. Existing words, other examples and later edits survive.
    func undoSavedCorrection(_ receipt: SavedCorrection) async throws -> Bool {
        try await self.undoOutcome(receipt) == .undone
    }

    func undoOutcome(_ receipt: SavedCorrection) async throws -> UndoOutcome {
        try await self.undoOutcome(receipt, revisionAt: nil)
    }

    private func undoOutcome(_ receipt: SavedCorrection, revisionAt: Date?) async throws -> UndoOutcome {
        guard !receipt.ownership.ended else { return .unavailable }
        if receipt.wasAlreadyPresent {
            self.observations.removeValue(forKey: receipt.id)
            return .unavailable
        }
        if let active = self.undoTasks[receipt.id] { return try await active.value }
        let admittedAt = revisionAt ?? self.ownershipNow()
        guard admittedAt.timeIntervalSince(receipt.savedAt) < Self.ownershipLifetime else { return .expired }
        let task = Task { @MainActor in
            let outcome = try await self.performUndo(receipt, isRevision: revisionAt != nil, admittedAt: admittedAt)
            // A save waiting for this Undo can resume before its caller and must not replace the removed sample.
            if outcome == .undone { receipt.ownership.ended = true }
            return outcome
        }
        self.undoTasks[receipt.id] = task
        defer { self.undoTasks.removeValue(forKey: receipt.id) }
        return try await task.value
    }

    private func performUndo(_ receipt: SavedCorrection, isRevision: Bool, admittedAt: Date) async throws -> UndoOutcome {
        while self.replacingSample == receipt.id, let work = self.task { await work.value }
        guard !receipt.ownership.ended else { return .unavailable }
        self.observations.removeValue(forKey: receipt.id)
        guard receipt.isCurrent, PrivateProfileStorage.isReadable(self.profile), !self.retired else {
            throw PronunciationDictionaryStoreError.staleEvidence
        }
        // A revision can reuse this request ID for a different dictionary entry.
        self.discardPendingEvidence(receipt.historyRequestID ?? receipt.id, entryID: receipt.entry.id)
        let profiles = await self.store.allProfiles()
        guard !receipt.ownership.ended else { return .unavailable }
        let matches = profiles.filter { $0.dictionaryEntryID == receipt.entry.id }.flatMap { profile in
            profile.enrollments.filter { $0.originalAudioID == receipt.id }.map { (profile, $0) }
        }
        // Both the field and history now retain the exact published clip receipt.
        if !matches.isEmpty, self.sampleOwners.object(forKey: receipt.id as NSUUID) === receipt.ownership {
            guard matches.count == 1, let (stored, capture) = matches.first else { return .unavailable }
            try Task.checkCancellation()
            guard receipt.isCurrent, !self.retired else { throw PronunciationDictionaryStoreError.staleEvidence }
            try await self.store.removeSavedSample(capture, dictionaryEntryID: receipt.entry.id, expectedProfileLabel: stored.label)
        } else {
            guard self.wordOnlyCorrections[receipt.id]?.receipt.ownership === receipt.ownership ||
                self.confirmationOwner(of: receipt.id, ownership: receipt.ownership) != nil else { return .unavailable }
            try Task.checkCancellation()
        }
        let remaining = await self.store.allProfiles()
        guard !receipt.ownership.ended else { return .unavailable }
        guard receipt.isCurrent, PrivateProfileStorage.isReadable(self.profile), !self.retired else {
            throw PronunciationDictionaryStoreError.staleEvidence
        }
        if let confirmationOwner = self.confirmationOwner(of: receipt.id, ownership: receipt.ownership) {
            self.confirmations[confirmationOwner]?.removeValue(forKey: receipt.id)
            return .undone
        }
        self.retireSave(receipt, isRevision: isRevision, remaining: remaining, at: admittedAt)
        return .undone
    }

    /// The store already moved this occurrence to another word. Retire what the old save added to the dictionary.
    private func finishReplacement(of receipt: SavedCorrection, sampleWasReplaced: Bool) async {
        // An Undo already retired this save. Anything stored under its ID now belongs to a newer one.
        guard !receipt.ownership.ended else { return }
        receipt.ownership.ended = true
        if let parent = self.confirmationOwner(of: receipt.id, ownership: receipt.ownership) {
            self.confirmations[parent]?.removeValue(forKey: receipt.id)
        }
        guard sampleWasReplaced || self.wordOnlyCorrections[receipt.id]?.entry == receipt.entry else { return }
        self.observations.removeValue(forKey: receipt.id)
        self.discardPendingEvidence(receipt.historyRequestID ?? receipt.id, entryID: receipt.entry.id)
        let remaining = await self.store.allProfiles()
        guard receipt.isCurrent, PrivateProfileStorage.isReadable(self.profile), !self.retired else { return }
        self.retireSave(receipt, isRevision: false, remaining: remaining, at: self.ownershipNow())
    }

    /// Returns true if another approval took over the spelling.
    @discardableResult
    private func releaseWordSave(_ receipt: SavedCorrection, transferIfConfirmed: Bool) -> Bool {
        guard let previous = self.wordOnlyCorrections[receipt.id], previous.receipt.ownership === receipt.ownership else { return false }
        self.wordOnlyCorrections.removeValue(forKey: receipt.id)
        var confirmations = self.confirmations.removeValue(forKey: receipt.id) ?? [:]
        // Retiring one occurrence differs from an explicit Undo of the rule.
        // Transfer its ownership to a still-confirmed independent occurrence.
        if transferIfConfirmed, let (sample, confirmation) = confirmations.first(where: {
            $0.value.edit.isConfirmed(as: receipt.correctedText) || self.pendingRetractions.contains($0.value.edit.approvalID)
        }) {
            let successor = SavedCorrection(id: sample,
                entry: receipt.entry,
                heardText: receipt.heardText,
                correctedText: receipt.correctedText,
                profile: receipt.profile,
                createdEntry: receipt.createdEntry,
                audioWasSaved: false,
                addedTrigger: receipt.addedTrigger,
                historyRequestID: confirmation.edit.requestID,
                savedAt: previous.savedAt,
                ownership: confirmation.ownership)
            self.wordOnlyCorrections[sample] = WordSave(receipt: successor, expected: previous.expected, history: confirmation.edit)
            confirmations.removeValue(forKey: sample)
            if !confirmations.isEmpty { self.confirmations[sample] = confirmations }
            return true
        }
        return false
    }

    /// Give up the word or spelling this save added, unless something else still needs it.
    private func retireSave(_ receipt: SavedCorrection, isRevision: Bool, remaining: [PronunciationDictionaryProfile], at now: Date) {
        guard !self.releaseWordSave(receipt, transferIfConfirmed: isRevision) else { return }
        let id = receipt.entry.id
        var entries = self.settings.customDictionaryEntries
        if let index = entries.firstIndex(where: { $0.id == id }) {
            let current = entries[index]
            let ownsCurrent = self.createdEntries[id].map {
                $0.entry == current && now.timeIntervalSince($0.savedAt) < Self.ownershipLifetime
            } ?? false
            if receipt.createdEntry, ownsCurrent,
               !remaining.contains(where: { $0.dictionaryEntryID == id }),
               !self.queue.contains(where: { $0.entry.id == id }),
               !self.wordOnlyCorrections.values.contains(where: {
                   $0.entry.id == id && now.timeIntervalSince($0.savedAt) < Self.ownershipLifetime
               }) {
                entries.remove(at: index)
                self.createdEntries.removeValue(forKey: id)
                self.editedEntries.removeValue(forKey: id)
                self.settings.customDictionaryEntries = entries
            } else if let added = receipt.addedTrigger, self.editedEntries[id] == current,
                      let position = current.triggers.firstIndex(of: added) {
                entries[index].triggers.remove(at: position)
                // Only a successful Undo of a sibling approval may shorten the
                // expected prefix. Manual edits still invalidate pending evidence.
                for (event, sibling) in self.wordOnlyCorrections where sibling.entry.id == id &&
                    sibling.expected.triggers.indices.contains(position) && current.triggers.starts(with: sibling.expected.triggers) {
                    self.wordOnlyCorrections[event]?.expected.triggers.remove(at: position)
                }
                self.editedEntries[id] = entries[index]
                if ownsCurrent { self.createdEntries[id]?.entry = entries[index] }
                self.settings.customDictionaryEntries = entries
            }
        }
    }

    /// Block restarts before cancelling, then join the worker including provider retirement.
    func pauseForForegroundAdmission() async {
        self.foregroundAdmissions += 1
        let work = self.task
        work?.cancel()
        await work?.value
    }

    func resumeAfterForegroundAdmission() {
        precondition(self.foregroundAdmissions > 0)
        self.foregroundAdmissions -= 1
        self.drain()
    }

    func prepareForPrivateProfileTransition() async {
        self.retired = true
        self.queue.removeAll()
        self.removedOccurrences.removeAll()
        self.recentCorrections.removeAll()
        self.acousticApprovals.removeAll()
        self.publishingEdit = nil
        self.sampleOwners.removeAllObjects()
        self.createdEntries.removeAll()
        self.wordOnlyCorrections.removeAll()
        self.observations.removeAll()
        self.confirmations.removeAll()
        self.pendingRetractions.removeAll()
        self.historyEdits.removeAll()
        self.historyTask?.cancel()
        self.editedEntries.removeAll()
        let work = self.task, expiry = self.expiryTask
        let undos = Array(self.undoTasks.values)
        work?.cancel(); expiry?.cancel()
        for undo in undos { undo.cancel() }
        await work?.value; await expiry?.value
        await self.historyTask?.value
        for undo in undos { _ = try? await undo.value }
        self.undoTasks.removeAll()
        self.task = nil; self.expiryTask = nil
    }

    func learn(
        entry: SettingsStore.CustomDictionaryEntry,
        evidenceID: UUID,
        evidence: DictionaryLearningAudioEvidence
    ) {
        guard !evidence.samples.isEmpty, evidence.samples.count <= 238_080 else { return }
        self.enqueue(entry: entry, evidenceID: evidenceID, explicitHistory: false,
            retainedEvidenceBytes: Self.retainedBytes(evidence), isValid: { true }, prepare: { evidence })
    }

    /// A completed correction already approves the spelling. Keep original-audio
    /// publication in this worker, including retries, cancellation and profile ownership.
    @discardableResult
    func learnCorrection(
        candidate: AutomaticDictionaryCorrectionCandidate,
        evidence: DictionaryLearningAudioEvidence,
        evidenceID: UUID = UUID(),
        isValid: @escaping @MainActor () -> Bool,
        didSave: (@MainActor (SavedCorrection) -> Void)? = nil,
        didFail: (@MainActor () -> Void)? = nil,
        beforePreparation: (@MainActor () async -> Void)? = nil
    ) -> Bool {
        let label = candidate.correctedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SettingsStore.shared.automaticDictionaryLearningEnabled,
              DictionaryCorrectionEditPolicy.isTerm(label) else { return false }
        guard let entry = Self.correctionTarget(label: label, entries: SettingsStore.shared.customDictionaryEntries) else { return false }
        let wasNew = !SettingsStore.shared.customDictionaryEntries.contains(entry)
        let eligible: @MainActor () -> Bool = {
            guard SettingsStore.shared.automaticDictionaryLearningEnabled, isValid() else { return false }
            return Self.entryStillEligible(entry, entries: SettingsStore.shared.customDictionaryEntries, allowMissing: wasNew)
        }
        return self.enqueue(entry: entry, evidenceID: evidenceID, explicitHistory: false,
            retainedEvidenceBytes: Self.retainedBytes(evidence), isValid: eligible,
            isCurrentBeforePreparation: eligible, publishTarget: {
                guard eligible() else { return .rejected }
                if SettingsStore.shared.customDictionaryEntries.contains(where: { $0.id == entry.id }) { return .unchanged }
                SettingsStore.shared.customDictionaryEntries.append(entry)
                return .created
            }, didPersist: didSave, didFail: didFail, prepare: {
                await beforePreparation?()
                return eligible() ? evidence : nil
            })
    }

    /// Another correction may append a spelling while the recognizer is busy.
    static func entryStillEligible(_ entry: SettingsStore.CustomDictionaryEntry,
                                   entries: [SettingsStore.CustomDictionaryEntry], allowMissing: Bool) -> Bool {
        let matches = entries.filter { $0.id == entry.id || $0.replacement.caseInsensitiveCompare(entry.replacement) == .orderedSame }
        guard !matches.isEmpty else { return allowMissing }
        guard matches.count == 1, let current = matches.first else { return false }
        return current.id == entry.id && current.replacement == entry.replacement &&
            current.caseSensitive == entry.caseSensitive && current.triggers.starts(with: entry.triggers)
    }

    static func retainedBytes(_ evidence: DictionaryLearningAudioEvidence) -> Int {
        let featureValues = evidence.featureFrames.reduce(0) { $0 + $1.frames.values.count }
        return (evidence.samples.count + featureValues) * MemoryLayout<Float>.size
    }

    static func correctionTarget(label: String, entries: [SettingsStore.CustomDictionaryEntry]) -> SettingsStore.CustomDictionaryEntry? {
        guard DictionaryCorrectionEditPolicy.isTerm(label) else { return nil }
        let matches = entries.filter { $0.replacement.caseInsensitiveCompare(label) == .orderedSame }
        guard matches.count <= 1 else { return nil }
        if let existing = matches.first { return existing }
        var bytes = Array(SHA256.hash(data: Data(("history-acoustic-entry:" + label.lowercased()).utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x80
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        let identifier = UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                                     bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
        return SettingsStore.CustomDictionaryEntry(id: identifier, triggers: [], replacement: label)
    }

    /// History preparation shares the same bounded, joined, profile-owned worker as enrollment.
    @discardableResult
    func enqueue(
        entry: SettingsStore.CustomDictionaryEntry, evidenceID: UUID, explicitHistory: Bool = true,
        acousticEdit: HistoryEdit? = nil,
        retainedEvidenceBytes: Int = 0,
        isValid: @escaping @MainActor () -> Bool,
        isCurrentBeforePreparation: (@MainActor () -> Bool)? = nil,
        publishTarget: (@MainActor () -> TargetPublication)? = nil,
        didPublishTarget: (@MainActor () -> Void)? = nil,
        didPersist: (@MainActor (SavedCorrection) -> Void)? = nil,
        didFail: (@MainActor () -> Void)? = nil,
        prepare: @escaping @MainActor () async throws -> DictionaryLearningAudioEvidence?
    ) -> Bool {
        guard !self.retired, PrivateProfileStorage.isReadable(self.profile), PrivateProfileStorage.acceptsNewWork,
              DictionaryMatcherExperiment.sharedFeaturesEnabled, isValid() else { return false }
        self.pruneExpired()
        guard !self.queue.contains(where: { $0.evidenceID == evidenceID }) else { return false }
        // History requests retain metadata only; observed edits retain resolved clips.
        // Allow a burst of sequential corrections while bounding both count and bytes.
        let maximumRetainedBytes = 128 * 1024 * 1024
        guard self.queue.count < 32, retainedEvidenceBytes >= 0,
              retainedEvidenceBytes <= maximumRetainedBytes - self.queue.reduce(0, { $0 + $1.retainedEvidenceBytes }) else {
            DebugLogger.shared.warning(
                "DICTIONARY_CORRECTION audio_skipped reason=queue_or_memory_limit",
                source: "DictionaryLearning"
            )
            return false
        }
        let wordID = explicitHistory ? self.wordOnlyCorrections.first(where: { $0.value.history?.requestID == evidenceID })?.key ?? evidenceID : evidenceID
        let current: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            if let word = self.wordOnlyCorrections[wordID], word.entry == entry {
                return self.isCurrent(word.expected)
            }
            return self.isCurrent(entry)
        }
        // Expiry can free the ID before the cancelled worker has finished.
        // Its late return must not trigger a fallback for the replacement.
        if self.activeRequest?.evidenceID == evidenceID { self.activeRequest = nil }
        self.admission += 1
        self.queue.append(Request(
            admission: self.admission,
            entry: entry,
            evidenceID: evidenceID,
            acousticEdit: explicitHistory && acousticEdit?.requestID == evidenceID ? acousticEdit : nil,
            prepare: prepare,
            isValid: isValid,
            isCurrentBeforePreparation: isCurrentBeforePreparation ?? current,
            isCurrentForPersistence: publishTarget == nil ? current : (isCurrentBeforePreparation ?? current),
            isPublished: current,
            publishTarget: publishTarget,
            didPublishTarget: didPublishTarget,
            didPersist: didPersist,
            didFail: didFail,
            explicitHistory: explicitHistory,
            expiresAt: Date().addingTimeInterval(self.lifetime),
            pronunciationGeneration: DictionaryMatcherExperiment.generation,
            retainedEvidenceBytes: retainedEvidenceBytes
        ))
        self.drain()
        self.scheduleExpiry()
        return true
    }

    private func drain() {
        self.pruneExpired()
        guard !self.retired, self.foregroundAdmissions == 0, PrivateProfileStorage.isReadable(self.profile), self.task == nil,
              let request = self.queue.first(where: { $0.explicitHistory ? self.canProcessHistory() : self.canProcess() }) else { return }
        self.activeRequest = request
        self.task = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            var retry = false
            var notifyPublication = false
            var addedProvisionalWord = false
            var revoked = false
            var persisted: SavedCorrection?
            var warmModelKey: String?
            defer {
                // Clean up only the exact append made by this publication. A later
                // manual edit, profile change or retraction must win.
                if addedProvisionalWord, !self.retired, PrivateProfileStorage.isReadable(self.profile),
                   !self.wordOnlyCorrections.values.contains(where: { $0.entry.id == request.entry.id }) {
                    var entries = self.dictionaryEntries
                    if let index = entries.firstIndex(of: request.entry),
                       entries.count(where: { $0.id == request.entry.id }) == 1 {
                        entries.remove(at: index)
                        self.settings.customDictionaryEntries = entries
                    }
                }
                // A retraction can replace this admission while the store is suspended.
                // Release only our slot before a callback can enqueue the same ID again.
                let completed = !retry && !self.retired && self.activeRequest?.admission == request.admission
                self.activeRequest = nil
                if completed {
                    self.queue.removeAll { $0.admission == request.admission }
                    if let persisted {
                        self.reportSuccess(request, receipt: persisted, createdTarget: notifyPublication, warmModelKey: warmModelKey)
                    } else if !revoked {
                        self.reportFailure(request)
                    }
                }
                self.pruneRemovedOccurrences()
                self.task = nil
                self.drain()
                self.scheduleExpiry()
            }
            guard self.activeRequest?.admission == request.admission, !self.retired, request.isCurrentBeforePreparation(),
                  request.isValid(), request.pronunciationGeneration == DictionaryMatcherExperiment.generation else { return }
            let canPersistRequest: @MainActor @Sendable () -> Bool = {
                request.expiresAt > Date() && request.isCurrentForPersistence() && request.isValid() &&
                    request.pronunciationGeneration == DictionaryMatcherExperiment.generation
            }
            var preparedRevision: PronunciationDictionaryStore.Revision?
            var didConfirm = false
            do {
                let evidence = try await request.prepare()
                try Task.checkCancellation()
                guard let evidence, !evidence.samples.isEmpty, evidence.samples.count <= 238_080 else { return }
                guard let samples = evidence.sourceFocalRange,
                      !self.wasRemoved(evidence, samples: samples, request: request) else { return }
                guard canPersistRequest() else { return }
                let revision = await self.store.revision(for: request.entry.id)
                preparedRevision = revision
                let capture = try await self.extract(evidence)
                try Task.checkCancellation()
                let occurrence = Occurrence(recordingID: evidence.recordingID,
                    modelKey: evidence.modelKey,
                    words: evidence.sourceWordRange,
                    samples: samples)
                if let candidate = self.replacement(for: occurrence, movingTo: request.entry.id),
                   let undo = self.undoTasks[candidate.id] { _ = try? await undo.value }
                let previous = self.replacement(for: occurrence, movingTo: request.entry.id)
                try Task.checkCancellation()
                guard canPersistRequest() else { return }
                let sampleID = request.sampleID(for: evidence.modelKey)
                var replaced = false
                let confirm: @MainActor @Sendable (Bool) throws -> Void = { didReplace in
                    try Task.checkCancellation()
                    guard !self.retired, self.activeRequest?.admission == request.admission,
                          PrivateProfileStorage.isReadable(self.profile), canPersistRequest() else {
                        throw CancellationError()
                    }
                    self.publishingEdit = request.acousticEdit
                    didConfirm = true
                    replaced = didReplace
                    if let publish = request.publishTarget {
                        let entries = self.dictionaryEntries
                        switch publish() {
                        case .rejected: throw CancellationError()
                        case .created:
                            notifyPublication = true
                            addedProvisionalWord = !entries.contains(where: { $0.id == request.entry.id })
                        case .unchanged: break
                        }
                    }
                    // A queued Undo or the expiry boundary may have been reached in the store.
                    if let previous, self.replacement(for: occurrence, movingTo: request.entry.id)?.ownership !== previous.ownership {
                        throw PronunciationDictionaryStoreError.staleEvidence
                    }
                }
                self.replacingSample = previous?.id
                defer {
                    self.replacingSample = nil
                    self.publishingEdit = nil
                }
                let inserted = try await self.store.learnOriginalAudio(
                    entryID: request.entry.id,
                    label: request.entry.replacement,
                    evidenceID: sampleID,
                    evidence: evidence,
                    capture: capture,
                    expectedRevision: revision,
                    replacing: previous.map { ($0.entry.id, $0.id) },
                    confirmPublication: confirm,
                    canPersist: { DictionaryMatcherExperiment.sharedFeaturesEnabled && request.pronunciationGeneration == DictionaryMatcherExperiment.generation }
                )
                // Existing evidence has no new files to stage. It still needs the
                // same decision before it can be acknowledged or replace a word.
                if !inserted { try confirm(false) }
                addedProvisionalWord = false
                if inserted {
                    let ownershipDate = self.ownershipNow()
                    self.createdEntries = self.createdEntries.filter { ownershipDate.timeIntervalSince($0.value.savedAt) < Self.ownershipLifetime }
                    if notifyPublication { self.createdEntries[request.entry.id] = (request.entry, ownershipDate) }
                    if self.createdEntries.count > 128,
                       let oldest = self.createdEntries.filter({ candidate in
                           !self.wordOnlyCorrections.values.contains { $0.entry.id == candidate.key }
                       }).min(by: { $0.value.savedAt < $1.value.savedAt })?.key {
                        self.createdEntries.removeValue(forKey: oldest)
                    }
                    let save = self.claimSample(sampleID, request: request, heardText: evidence.observedText, replacing: previous, at: ownershipDate)
                    Self.remember(save, at: ownershipDate, for: occurrence, in: &self.recentCorrections)
                    if let approval = save.acousticEdit?.approvalID {
                        Self.remember(save, at: ownershipDate, for: approval, in: &self.acousticApprovals)
                    }
                    if let previous { await self.finishReplacement(of: previous, sampleWasReplaced: replaced) }
                    persisted = save
                    warmModelKey = evidence.modelKey
                } else {
                    if let previous {
                        // This word already holds the same speech, so nothing new was written.
                        // A failed removal keeps the old sample for the next attempt. An Undo already waiting
                        // for this worker removes the sample itself, so joining it here would never end.
                        self.replacingSample = nil
                        if self.undoTasks[previous.id] == nil, await (try? self.undoSavedCorrection(previous)) != nil {
                            self.recentCorrections.removeValue(forKey: occurrence)
                        }
                    }
                    // Idempotent enrollment is still a completed correction.
                    // Acknowledging it must not grant Undo over an older sample.
                    persisted = SavedCorrection(
                        id: sampleID,
                        entry: request.entry,
                        heardText: evidence.observedText,
                        correctedText: request.entry.replacement,
                        profile: self.profile,
                        createdEntry: false,
                        wasAlreadyPresent: true
                    )
                }
                DebugLogger.shared.info(
                    inserted ? "Original pronunciation evidence saved" : "Original pronunciation evidence already present",
                    source: "DictionaryLearning"
                )
            } catch is CancellationError {
                // A missing word is allowed only before its first approval. After
                // publishing, neither a retry nor a spelling fallback may recreate it.
                if didConfirm, Task.isCancelled, let preparedRevision {
                    let current = await self.store.revision(for: request.entry.id)
                    revoked = current != preparedRevision || !request.isPublished()
                }
                retry = !revoked && Task.isCancelled && request.expiresAt > Date()
            } catch PronunciationDictionaryStoreError.staleEvidence {
                // Removing another example changes this word's store revision.
                // Retry the still-admitted event with a fresh snapshot; renamed,
                // removed or concealed targets remain rejected by their guards.
                // An intervening deletion after confirmation must not recreate the target.
                revoked = didConfirm
                if !didConfirm, let preparedRevision, request.expiresAt > Date(), request.isValid(),
                   request.isCurrentBeforePreparation(), request.pronunciationGeneration == DictionaryMatcherExperiment.generation {
                    let currentRevision = await self.store.revision(for: request.entry.id)
                    retry = currentRevision != preparedRevision
                }
            } catch {
                DebugLogger.shared.warning(
                    "DICTIONARY_CORRECTION audio_skipped reason=preparation_failed",
                    source: "DictionaryLearning"
                )
            }
        }
    }

    private func reportSuccess(_ request: Request, receipt: SavedCorrection, createdTarget: Bool, warmModelKey: String?) {
        // Each callback can synchronously change the approval or the visible profile.
        func isCurrent() -> Bool {
            !self.retired && receipt.isCurrent && request.isValid() &&
                request.pronunciationGeneration == DictionaryMatcherExperiment.generation && request.isPublished()
        }
        if let didPersist = request.didPersist {
            guard isCurrent() else { return }
            didPersist(receipt)
        }
        if createdTarget, let didPublishTarget = request.didPublishTarget {
            guard isCurrent() else { return }
            didPublishTarget()
        }
        // Optional preparation must not invalidate a committed save before its receipt.
        if let warmModelKey, !Task.isCancelled, request.expiresAt > Date(), isCurrent() {
            self.prepareSavedPronunciations(warmModelKey)
        }
    }

    private func reportFailure(_ request: Request) {
        guard !self.retired, PrivateProfileStorage.isReadable(self.profile), PrivateProfileStorage.acceptsNewWork,
              request.isValid(), request.isCurrentBeforePreparation(),
              request.pronunciationGeneration == DictionaryMatcherExperiment.generation else { return }
        request.didFail?()
    }

    private func pruneExpired() {
        let now = Date().timeIntervalSinceReferenceDate
        let expired = self.queue.filter { $0.expiresAt.timeIntervalSinceReferenceDate <= now }
        let active = self.activeRequest?.admission
        if expired.contains(where: { $0.admission == active }) { self.task?.cancel() }
        self.queue.removeAll { $0.expiresAt.timeIntervalSinceReferenceDate <= now }
        for request in expired where request.admission != active {
            self.reportFailure(request)
        }
        self.pruneRemovedOccurrences()
    }

    private func wasRemoved(_ evidence: DictionaryLearningAudioEvidence, samples: Range<Int>, request: Request) -> Bool {
        self.removedOccurrences.contains {
            $0.entryID == request.entry.id && $0.modelKey == evidence.modelKey &&
                $0.recordingID == evidence.recordingID && $0.focalRange == samples && request.admission <= $0.throughAdmission
        }
    }

    private func pruneRemovedOccurrences() {
        self.removedOccurrences.removeAll { occurrence in
            !self.queue.contains { $0.entry.id == occurrence.entryID && $0.admission <= occurrence.throughAdmission }
        }
    }

    private func scheduleExpiry() {
        self.expiryTask?.cancel()
        guard let expiry = self.queue.map(\.expiresAt).min() else { self.expiryTask = nil; return }
        let delay = max(0, expiry.timeIntervalSinceNow)
        self.expiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.pruneExpired()
            self?.drain()
            self?.scheduleExpiry()
        }
    }
}

actor OriginalAudioEmbeddingExtractor {
    @concurrent static func extract(_ evidence: DictionaryLearningAudioEvidence) async throws -> PronunciationEnrollmentCapture {
        try Task.checkCancellation()
        #if arch(arm64)
        guard let descriptor = ParakeetSpeechModelCatalog.descriptor(forInstalledPronunciationModelKey: evidence.modelKey) else {
            if ParakeetSpeechModelCatalog.isOutdatedCompactPronunciationModelKey(evidence.modelKey) {
                throw PronunciationDictionaryStoreError.outdatedModelRevision
            }
            throw PronunciationDictionaryStoreError.inconsistentEnrollment
        }
        let version = descriptor.asrModelVersion
        let directory = AppModelPaths.parakeet(for: version)
        guard descriptor.installationRevisionMatches(at: directory),
              descriptor.variant == .v2 || descriptor.variant == .v3 || descriptor.installedArchiveSHA256(at: directory) == descriptor.archiveSHA256
        else {
            throw PronunciationDictionaryStoreError.outdatedModelRevision
        }
        let models = try await LocalParakeetModelLoader.load(
            from: directory,
            version: version,
            archiveSHA256: descriptor.archiveSHA256
        )
        try Task.checkCancellation()
        guard descriptor.installationRevisionMatches(at: directory) else {
            throw PronunciationDictionaryStoreError.outdatedModelRevision
        }
        try Task.checkCancellation()
        let manager = AsrManager(config: ASRConfig(
            tdtConfig: TdtConfig(blankId: version.blankId),
            encoderHiddenSize: version.encoderHiddenSize
        ))
        do {
            try await manager.initialize(models: models)
            let embedding = try await manager.pronunciationEmbedding(
                audioSamples: evidence.samples,
                focalSampleRange: evidence.focalSampleRange
            )
            await manager.cleanup()
            try Task.checkCancellation()
            return PronunciationEnrollmentCapture(
                values: embedding.values,
                sourceFrameCount: embedding.sourceFrameCount,
                modelKey: evidence.modelKey
            )
        } catch {
            await manager.cleanup()
            throw error
        }
        #else
        throw PronunciationDictionaryStoreError.inconsistentEnrollment
        #endif
    }
}
