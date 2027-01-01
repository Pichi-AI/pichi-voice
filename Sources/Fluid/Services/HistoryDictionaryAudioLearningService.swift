import CryptoKit
import Foundation

/// Converts one explicitly selected retained recording into the existing bounded
/// evidence carrier. The dictionary wizard remains the only pronunciation editor.
@MainActor
final class HistoryDictionaryAudioLearningService {
    static let shared = HistoryDictionaryAudioLearningService()
    private let historyStore: TranscriptionHistoryStore?
    private let learning: DictionaryAudioLearningService?
    private let overlay: DictionaryCorrectionOverlayController?

    init(historyStore: TranscriptionHistoryStore? = nil, learning: DictionaryAudioLearningService? = nil,
         overlay: DictionaryCorrectionOverlayController? = nil) {
        self.historyStore = historyStore
        self.learning = learning
        self.overlay = overlay
    }

    func enrich(candidate: AutomaticDictionaryCorrectionCandidate, selection: DictionaryHistoryWordSelection, correctionPlan: DictionaryCorrectionReplacementPlan? = nil) async -> AutomaticDictionaryCorrectionCandidate {
        guard DictionaryMatcherExperiment.sharedFeaturesEnabled,
              PrivateProfileStorage.isReadable(selection.profile), PrivateProfileStorage.acceptsNewWork,
              let initial = self.currentEntry(selection: selection, candidate: candidate, correctionPlan: correctionPlan),
              let audio = initial.audio,
              let url = DictationAudioHistoryStore.scoped(to: selection.profile).audioFileURL(for: initial) else { return candidate }
        do {
            let recording = try await AppServices.shared.asr.historyDictionaryRecording(
                fileURL: url, recordingID: Self.recordingID(entryID: initial.id, fileName: audio.fileName), profile: selection.profile
            )
            try Task.checkCancellation()
            guard let current = self.currentEntry(selection: selection, candidate: candidate, correctionPlan: correctionPlan),
                  current.rawText == initial.rawText, current.audio == audio else { return candidate }
            let alignment = Self.alignmentSelection(history: initial, selection: selection, candidate: candidate, plan: correctionPlan)
            let context = DictionaryLearningCorrectionContext(recording: recording, delivered: alignment.text,
                selected: alignment.range, replacements: initial.dictionaryReplacements)
            let evidence = try DictionaryLearningAlignmentResolver.resolve(
                recording: recording, deliveredTextBeforeEdit: context.deliveredTextBeforeEdit,
                selectedUTF16Range: context.selectedUTF16Range, observedText: alignment.observed
            )
            var enriched = candidate
            enriched.audioEvidence = evidence
            return enriched
        } catch {
            // Missing or ambiguous old alignment falls back to the same wizard;
            // no guessed interval and no unrelated recording are substituted.
            return candidate
        }
    }

    /// Called only after a committed edit. Scope retraction to the selected fragment,
    /// never to an automatic repeat, a moved neighbour or a removed history row.
    func retractReplacedApproval(previous: TranscriptionHistoryEntry, range: NSRange, profile: PrivateProfileSnapshot) {
        guard PrivateProfileStorage.isReadable(profile), PrivateProfileStorage.acceptsNewWork,
              let replaced = previous.sourceFragments.first(where: { $0.range == range && $0.isValid(in: previous.sourceTranscriptText) }),
              let approval = replaced.correctionID, let original = replaced.originalRange else { return }
        let history = self.historyStore ?? .shared
        let worker = self.learning ?? .shared
        let id = previous.id
        let raw = previous.rawText
        let edit = DictionaryAudioLearningService.HistoryEdit(entryID: id, original: original, approvalID: approval, requestID: nil, history: history)
        worker.enqueueRetraction(edit) {
            guard !Task.isCancelled, PrivateProfileStorage.isReadable(profile), PrivateProfileStorage.acceptsNewWork,
                  let current = history.entries.first(where: { $0.id == id }),
                  current.rawText.utf16.elementsEqual(raw.utf16),
                  !current.sourceFragments.contains(where: { $0.correctionID == approval }),
                  let old = try? await worker.retractHistoryApproval(edit) else { return }
            (self.overlay ?? .shared).withdrawSavedCorrection(old.id)
        }
    }

    /// Only a fresh, exactly mapped edit can approve a spelling. "Use original audio"
    /// is a replay of an existing fragment and stays on the acoustic path.
    @discardableResult
    func enqueueInline(candidate: AutomaticDictionaryCorrectionCandidate, selection: DictionaryHistoryWordSelection, expectedText: String,
                       correctionPlan: DictionaryCorrectionReplacementPlan? = nil) -> Bool {
        guard let plan = correctionPlan ?? DictionaryCorrectionReplacementPlan(sourceText: selection.sourceText,
                  range: selection.range, replacement: candidate.correctedText),
              selection.isOriginal, candidate.negativeCorrection == nil, candidate.sourceUTF16Range == selection.range,
              plan.isCurrent(in: selection.sourceText), plan.text.utf16.elementsEqual(expectedText.utf16),
              let confirmedRange = plan.mappedRange(selection.range),
              DictionaryCorrectionReplacementPlan.isValid(confirmedRange, in: expectedText),
              (expectedText as NSString).substring(with: confirmedRange) == candidate.correctedText,
              let history = self.currentEntry(selection: selection, candidate: candidate, correctionPlan: plan),
              history.sourceTranscriptText.utf16.elementsEqual(expectedText.utf16) else { return false }
        let worker = self.learning ?? .shared
        let entries = worker.dictionaryEntries
        guard let dictionaryEntry = Self.targetEntry(candidate: candidate, selection: selection, history: history, entries: entries) else { return false }
        let wasNew = !entries.contains(dictionaryEntry)
        let confirmation = history.sourceFragments.first { $0.range == confirmedRange && $0.text == candidate.correctedText && $0.isValid(in: expectedText) }
        let approvalID = confirmation?.correctionID
        let alignment = history.audio.map { _ in Self.alignmentSelection(history: history, selection: selection, candidate: candidate, plan: plan) }
        let replay = candidate.heardText == candidate.correctedText
        guard replay || worker.learningEnabled else { return false }
        let selectedModel = SettingsStore.shared.selectedSpeechModel
        let modelKey = history.audio == nil ? nil : AppServices.shared.asr.fileTranscriptionProvider.pronunciationProfileModelKey
        let generation = DictionaryMatcherExperiment.generation
        let identity = approvalID.map { "\(replay ? "replay" : "edit"):\($0)" } ?? "\(selection.range.location):\(selection.range.length):\(selection.sourceText)"
        let requestID = modelKey.map {
            Self.requestID(identity: "\(history.id):\(history.audio?.fileName ?? ""):\(dictionaryEntry.id):\(identity)", model: selectedModel.rawValue, modelKey: $0)
        }
        let approved: @MainActor () -> Bool = {
            guard PrivateProfileStorage.isReadable(selection.profile), PrivateProfileStorage.acceptsNewWork,
                  replay || worker.learningEnabled,
                  let current = (self.historyStore ?? .shared).entries.first(where: { $0.id == history.id }),
                  current.rawText.utf16.elementsEqual(history.rawText.utf16) else { return false }
            guard let approvalID else { return current.sourceTranscriptText.utf16.elementsEqual(expectedText.utf16) }
            return current.sourceFragments.contains {
                $0.correctionID == approvalID && $0.originalRange == confirmation?.originalRange &&
                    $0.text == candidate.correctedText && $0.isValid(in: current.sourceTranscriptText)
            }
        }
        func enqueueAudio(_ saved: DictionaryAudioLearningService.SavedCorrection?, edit: DictionaryAudioLearningService.HistoryEdit? = nil) -> Bool {
            guard let audio = history.audio, let modelKey, let requestID, let alignment,
                  let url = DictationAudioHistoryStore.scoped(to: selection.profile).audioFileURL(for: history) else { return false }
            return self.enqueueAudio(entry: saved?.entry ?? dictionaryEntry,
                worker: worker,
                evidenceID: requestID,
                receipt: saved,
                acousticEdit: !wasNew && saved == nil ? edit : nil,
                isValid: {
                    guard approved(), SettingsStore.shared.selectedSpeechModel == selectedModel,
                          AppServices.shared.asr.fileTranscriptionProvider.pronunciationProfileModelKey == modelKey,
                          DictionaryMatcherExperiment.sharedFeaturesEnabled, generation == DictionaryMatcherExperiment.generation,
                          FileManager.default.fileExists(atPath: url.path),
                          let current = (self.historyStore ?? .shared).entries.first(where: { $0.id == history.id }) else { return false }
                    return current.audio == audio && DictationAudioHistoryStore.scoped(to: selection.profile).audioFileURL(for: current) == url
                }, prepare: {
                    let recording = try await AppServices.shared.asr.historyDictionaryRecording(
                        fileURL: url, recordingID: Self.recordingID(entryID: history.id, fileName: audio.fileName), profile: selection.profile, ownedByLearningWorker: true
                    )
                    try Task.checkCancellation()
                    guard approved(), recording.alignment.modelKey == modelKey else { return nil }
                    let context = DictionaryLearningCorrectionContext(recording: recording, delivered: alignment.text,
                        selected: alignment.range, replacements: history.dictionaryReplacements)
                    let evidence = try DictionaryLearningAlignmentResolver.resolve(
                        recording: recording,
                        deliveredTextBeforeEdit: context.deliveredTextBeforeEdit,
                        selectedUTF16Range: context.selectedUTF16Range,
                        observedText: alignment.observed
                    )
                    // The newly decoded spelling belongs only to the audio sample.
                    let rawObserved = recording.alignment.words[evidence.sourceWordRange].map(\.text).joined(separator: " ")
                    guard let observed = DictionaryCorrectionEditPolicy.acousticSpelling(rawObserved) else { return nil }
                    return DictionaryLearningAudioEvidence(recordingID: evidence.recordingID,
                        modelKey: evidence.modelKey,
                        observedText: observed,
                        sourceWordRange: evidence.sourceWordRange,
                        sourceSampleRange: evidence.sourceSampleRange,
                        focalSampleRange: evidence.focalSampleRange,
                        samples: evidence.samples,
                        featureFrames: evidence.featureFrames)
                })
        }
        guard !replay, let approvalID, let original = confirmation?.originalRange,
              history.originalSourceRange(for: confirmedRange) == original,
              !history.dictionaryReplacements.contains(where: { NSIntersectionRange($0.range, original).length > 0 })
        else { return enqueueAudio(nil) }
        let edit = DictionaryAudioLearningService.HistoryEdit(entryID: history.id, original: original, approvalID: approvalID, requestID: requestID, history: self.historyStore ?? .shared)
        // A normalized acoustic spelling (e.g. R&D) can own its clip, never a text rule.
        guard selection.heardText == candidate.heardText,
              DictionaryCorrectionReplacementPlan.exactTermRanges(of: candidate.heardText, in: selection.sourceText, scope: selection.range) == [selection.range]
        else { return enqueueAudio(nil, edit: edit) }
        let sampleID = requestID.flatMap { id in modelKey.map { Self.sampleID(for: id, modelKey: $0) } } ?? approvalID
        return worker.enqueueHistoryEdit {
            guard approved() else { return }
            let prior: DictionaryAudioLearningService.SavedCorrection?
            do { prior = try await worker.supersedeHistoryEdit(edit) } catch { return }
            let panel = self.overlay ?? DictionaryCorrectionOverlayController.shared
            if let prior { panel.withdrawSavedCorrection(prior.id) }
            guard approved(), !Task.isCancelled,
                  DictionaryAudioLearningService.entryStillEligible(dictionaryEntry, entries: worker.dictionaryEntries, allowMissing: wasNew) else { return }
            let originalText = (history.rawText as NSString).substring(with: original)
            guard originalText != candidate.correctedText else { return }
            let confirmed = originalText == candidate.heardText ||
                (prior?.correctedText == candidate.heardText && prior?.heardText == originalText)
            guard confirmed, DictionaryCorrectionEditPolicy.allows(heard: originalText, corrected: candidate.correctedText) else {
                _ = enqueueAudio(nil, edit: edit)
                return
            }
            let correction = AutomaticDictionaryCorrectionCandidate(heardText: originalText, correctedText: candidate.correctedText)
            let receipt = worker.saveCorrectionWithoutAudio(candidate: correction, evidenceID: sampleID, learnSpelling: true, history: edit, isValid: approved)
            if let receipt { panel.showSavedCorrection(receipt) }
            _ = enqueueAudio(receipt, edit: edit)
        }
    }

    private func enqueueAudio(entry dictionaryEntry: SettingsStore.CustomDictionaryEntry, worker: DictionaryAudioLearningService,
                              evidenceID: UUID, receipt: DictionaryAudioLearningService.SavedCorrection?,
                              acousticEdit: DictionaryAudioLearningService.HistoryEdit?,
                              isValid approved: @escaping @MainActor () -> Bool,
                              prepare: @escaping @MainActor () async throws -> DictionaryLearningAudioEvidence?) -> Bool {
        let wasNew = !worker.dictionaryEntries.contains(dictionaryEntry)
        let isValid: @MainActor () -> Bool = {
            // For published targets the worker validates the expected trigger prefix, including sibling Undo.
            approved() && (!wasNew || DictionaryAudioLearningService.entryStillEligible(dictionaryEntry, entries: worker.dictionaryEntries, allowMissing: true))
        }
        let publishTarget: (@MainActor () -> DictionaryAudioLearningService.TargetPublication)?
        if wasNew {
            publishTarget = {
                guard isValid() else { return .rejected }
                return worker.publishHistoryTarget(dictionaryEntry)
            }
        } else {
            publishTarget = nil
        }
        return worker.enqueue(entry: dictionaryEntry,
            evidenceID: evidenceID,
            acousticEdit: acousticEdit,
            isValid: isValid,
            isCurrentBeforePreparation: wasNew ? isValid : nil,
            publishTarget: publishTarget,
            didPersist: { audio in
                guard receipt?.id == audio.id, !audio.wasAlreadyPresent else { return }
                (self.overlay ?? .shared).updateSavedCorrection(audio)
            }, prepare: prepare)
    }

    /// Explicit replay of persisted user-confirmed groups, through the same worker
    /// as inline Save. A caller cannot supply new spellings, intervals or audio paths.
    func enqueueSavedCorrection(entryID: UUID, fragmentIndex: Int, expectedSourceText: String) -> Int {
        let profile = PrivateProfileStorage.current
        guard PrivateProfileStorage.isReadable(profile), PrivateProfileStorage.acceptsNewWork,
              let entry = (self.historyStore ?? .shared).entries.first(where: { $0.id == entryID }),
              entry.sourceTranscriptText == expectedSourceText, entry.correctedRawText != nil, entry.audio != nil,
              (0..<128).contains(fragmentIndex), entry.sourceFragments.indices.contains(fragmentIndex) else { return 0 }
        let fragment = entry.sourceFragments[fragmentIndex]
        guard fragment.isValid(in: entry.sourceTranscriptText),
              let selection = DictionaryHistoryWordSelection(entryID: entry.id, sourceText: entry.sourceTranscriptText,
                  range: fragment.range, isOriginal: true) else { return 0 }
        let candidate = AutomaticDictionaryCorrectionCandidate(heardText: fragment.text, correctedText: fragment.text,
            sourceUTF16Range: fragment.range)
        return self.enqueueInline(candidate: candidate, selection: selection, expectedText: entry.sourceTranscriptText) ? 1 : 0
    }

    /// Existing spellings remain untouched; a new acoustic term never grants a text replacement.
    static func targetEntry(candidate: AutomaticDictionaryCorrectionCandidate, selection: DictionaryHistoryWordSelection,
                            history: TranscriptionHistoryEntry, entries: [SettingsStore.CustomDictionaryEntry]) -> SettingsStore.CustomDictionaryEntry? {
        let corrected = candidate.correctedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard DictionaryCorrectionEditPolicy.isTerm(corrected),
              let selected = DictionaryCorrectionEditPolicy.acousticSpelling(selection.heardText),
              let heard = DictionaryCorrectionEditPolicy.acousticSpelling(candidate.heardText), selected == heard else { return nil }
        if heard == corrected {
            guard history.correctedRawText != nil,
                  history.sourceFragments.contains(where: { $0.range == selection.range && $0.isValid(in: history.sourceTranscriptText) }) else { return nil }
        }
        return DictionaryAudioLearningService.correctionTarget(heard: "", corrected: corrected, entries: entries)?.entry
    }

    /// Deleting an old sample must not cancel a replay after an artifact
    /// change, even if both versions have the same display name.
    nonisolated static func requestID(identity: String, model: String, modelKey: String) -> UUID {
        self.stableID("history-request:\(model):\(modelKey.utf8.count):\(modelKey):\(identity)")
    }

    /// The sample ID also binds the actual alignment returned by the provider.
    nonisolated static func sampleID(for approval: UUID, modelKey: String) -> UUID {
        self.stableID("history-sample:\(approval.uuidString):\(modelKey)")
    }

    /// The same text always gives the same ID, so stored records can be found again.
    nonisolated static func stableID(_ text: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data(text.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x80
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    private func currentEntry(selection: DictionaryHistoryWordSelection, candidate: AutomaticDictionaryCorrectionCandidate,
                              correctionPlan: DictionaryCorrectionReplacementPlan? = nil) -> TranscriptionHistoryEntry? {
        guard PrivateProfileStorage.isReadable(selection.profile), PrivateProfileStorage.acceptsNewWork,
              let entry = (self.historyStore ?? .shared).entries.first(where: { $0.id == selection.entryID }) else { return nil }
        let expected = (correctionPlan ?? DictionaryCorrectionReplacementPlan(sourceText: selection.sourceText,
            range: selection.range, replacement: candidate.correctedText))?.text
        let currentText = selection.isOriginal ? entry.sourceTranscriptText : (entry.clipboardText ?? "")
        return currentText == selection.sourceText || currentText == expected ? entry : nil
    }

    private static func alignmentSelection(history: TranscriptionHistoryEntry, selection: DictionaryHistoryWordSelection,
                                           candidate: AutomaticDictionaryCorrectionCandidate,
                                           plan: DictionaryCorrectionReplacementPlan?) -> (text: String, range: NSRange, observed: String) {
        let currentRange = history.sourceTranscriptText == selection.sourceText ? selection.range :
            (plan ?? DictionaryCorrectionReplacementPlan(sourceText: selection.sourceText, range: selection.range,
                replacement: candidate.correctedText))?.mappedRange(selection.range)
        if let currentRange, let originalRange = history.originalSourceRange(for: currentRange) {
            let original = (history.rawText as NSString).substring(with: originalRange)
            if let observed = DictionaryCorrectionEditPolicy.acousticSpelling(original) {
                return (history.rawText, originalRange, observed)
            }
        }
        return (selection.sourceText, selection.range, candidate.heardText)
    }

    nonisolated static func recordingID(entryID: UUID, fileName: String) -> UUID {
        self.stableID(entryID.uuidString + ":" + fileName)
    }
}

extension PrivateDictationCaptureOutput {
    /// The field edit and a later replay of this exact WAV get one pronunciation vote.
    func learningRecordingForDelivery(_ recording: DictionaryLearningRecording?) -> DictionaryLearningRecording? {
        guard self.isVisible, let recording else { return nil }
        guard let admission, admission.acceptsDictionaryEvidence, let reservedAudioFileName else { return recording }
        let id = HistoryDictionaryAudioLearningService.recordingID(entryID: admission.entryID, fileName: reservedAudioFileName)
        return DictionaryLearningRecording(recording, id: id)
    }
}

nonisolated extension DictionaryLearningCorrectionContext {
    /// The dictionary may already have rewritten neighbours of the corrected word, so the
    /// delivered text no longer matches the recognized words. Put back what was heard there,
    /// and use it only when it repeats the recognition word for word.
    init(recording: DictionaryLearningRecording, delivered: String, selected: NSRange, replacements: [DictionaryHistoryReplacement]) {
        let recognized = recording.alignment.words.map(\.text).joined(separator: " ")
        let heard = Self.heardText(delivered, selected: selected, replacements: replacements)
            .flatMap { DictionaryLearningAlignmentResolver.hasSameWords($0.text, recognized) ? $0 : nil }
        self.init(recording: recording, deliveredTextBeforeEdit: heard?.text ?? delivered, selectedUTF16Range: heard?.range ?? selected)
    }

    private static func heardText(_ text: String, selected: NSRange,
                                  replacements: [DictionaryHistoryReplacement]) -> (text: String, range: NSRange)? {
        let hits = replacements.filter { $0.isValid(in: text) }.sorted { $0.location < $1.location }
        guard !hits.isEmpty, !hits.contains(where: { NSIntersectionRange($0.range, selected).length > 0 }),
              zip(hits, hits.dropFirst()).allSatisfy({ NSMaxRange($0.range) <= $1.location }) else { return nil }
        let result = NSMutableString(string: text)
        var range = selected
        for hit in hits.reversed() {
            result.replaceCharacters(in: hit.range, with: hit.heard)
            if hit.location < range.location { range.location += hit.heard.utf16.count - hit.length }
        }
        return (result as String, range)
    }
}

private extension DictionaryLearningRecording {
    /// Rebinding must neither renew the ASR lifetime nor revalidate or restore discarded PCM.
    init(_ recording: Self, id: UUID) {
        self.id = id
        self.expiresAt = recording.expiresAt
        self.alignment = recording.alignment
        self.samples = recording.samples
    }
}
