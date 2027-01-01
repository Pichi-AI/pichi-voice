import Foundation
import PichiGigaAM

/// Maps the existing private pronunciation store to fingerprint-bound learned features.
/// The pinned Core ML export can rebuild older GGUF references from admitted local PCM.
nonisolated enum GigaAMEncoderDictionaryStorage {
    private static var keyPrefix: String { "gigaam-dictionary/" + GigaAMEncoderFeatures.extractorVersion + "/" }

    static func modelKey(fingerprint: String) -> String { self.keyPrefix + fingerprint }

    /// Only this verified pair shares the pre-CTC layer and 40 ms clock.
    /// Positives are always recomputed. Stored vetoes retain their producer key.
    static func legacyReferenceKey(for target: String) -> String? {
        guard target == self.modelKey(fingerprint: GigaAMModelCatalog.coreMLModel.fingerprint) else { return nil }
        return self.modelKey(fingerprint: GigaAMModelCatalog.downloadableModel.fingerprint)
    }

    static func feedbackProfileKey(_ profile: PronunciationDictionaryProfile, modelKey: String) -> String {
        let base = DictionaryNegativeEvidenceResolver.profileKey(profile) + ":shared-features-v1"
        return profile.modelKey == modelKey ? base : base + ":" + modelKey
    }

    typealias Reencode = @Sendable ([Float]) async throws -> [DictionaryLearningFeatureFrames]

    /// Keep the identity used to fetch vetoes with the calibrated words, including cache hits.
    struct Preparation: Sendable {
        let words: [GigaAMEncoderDictionary.PreparedTerm]
        let diagnostics: [GigaAMEncoderDictionary.Diagnostic]
        var feedbackProfileKeys: [UUID: String] = [:]
    }

    private static func acceptsTransfer(_ modelKey: String) -> Bool {
        modelKey == self.modelKey(fingerprint: GigaAMModelCatalog.coreMLModel.fingerprint) ||
            modelKey == self.modelKey(fingerprint: GigaAMModelCatalog.downloadableModel.fingerprint)
    }

    private static func usableDonor(_ capture: PronunciationEnrollmentCapture, legacyKey: String?) -> Bool {
        if let legacyKey, capture.modelKey == legacyKey {
            return capture.inspectionID != nil && self.validCapture(capture, modelKey: legacyKey)
        }
        guard capture.extractorVersion == nil || capture.extractorVersion == "parakeet-encoder-mean-l2-v1" else { return false }
        if capture.isManualReference { return capture.inspectionID != nil }
        guard capture.sourceRecordingID != nil, capture.inspectionID != nil || capture.originalAudioID != nil,
              let range = capture.sourceFocalRange, !range.isEmpty, range.lowerBound >= 0,
              range.upperBound <= DictionaryLearningRecording.maximumSamples else { return false }
        return range.count <= 240_000
    }

    /// Freeze consent and the current dictionary labels before pinning any optional files.
    static func transferSelection(modelKey: String, entries: [SettingsStore.CustomDictionaryEntry], automaticLearning: Bool)
        -> (@Sendable (PronunciationDictionaryProfile) -> [PronunciationEnrollmentCapture])? {
        guard self.acceptsTransfer(modelKey), !entries.isEmpty, entries.count <= 4_096 else { return nil }
        let labels = Dictionary(entries.map { ($0.id, $0.replacement) }, uniquingKeysWith: { first, _ in first })
        let legacyKey = self.legacyReferenceKey(for: modelKey)
        return { profile in
            guard labels[profile.dictionaryEntryID] == profile.label,
                  profile.automaticMatchingEnabled == true || (automaticLearning && profile.hasOriginalAudio) else { return [] }
            // The store's registered fallback covers an absent profile. A partial Core ML
            // profile also needs access to the same GGUF recordings as optional donors.
            guard profile.modelKey == legacyKey || ParakeetSpeechModelCatalog.descriptor(forPronunciationModelKey: profile.modelKey) != nil else { return [] }
            return PronunciationDictionaryStore.transferCaptures(profile).filter {
                self.usableDonor($0, legacyKey: legacyKey) &&
                    ($0.isManualReference ? profile.automaticMatchingEnabled == true : automaticLearning)
            }
        }
    }

    private static func validModelKey(_ value: String) -> Bool {
        value.hasPrefix(self.keyPrefix) && value.utf8.count > self.keyPrefix.utf8.count && value.utf8.count <= 1_024 &&
            value.unicodeScalars.allSatisfy { $0.isASCII && !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.controlCharacters.contains($0) }
    }

    /// The profile metadata can stay unchanged while the bounded admission lease
    /// pins a different subset. Include that exact ordered subset in the cache key.
    static func admittedReferenceKey(_ read: PronunciationDictionaryStore.CaptureRead?) -> String {
        guard let read else { return "" }
        var parts: [String] = []
        let native = read.profiles
        parts.append(String(native.count))
        for (index, profile) in (native + read.transferProfiles).enumerated() {
            parts.append(profile.id)
            if index >= native.count { parts.append(DictionaryNegativeEvidenceResolver.profileKey(profile)) }
            let captures = read.matchingEnrollments(for: profile)
            parts.append(String(captures.count))
            for capture in captures {
                parts += [capture.inspectionID?.uuidString ?? "", capture.originalAudioID?.uuidString ?? "",
                          capture.sourceRecordingID?.uuidString ?? "", capture.extractorVersion ?? "", String(capture.sourceFrameCount)]
                if let range = capture.sourceFocalRange {
                    parts += [String(range.lowerBound), String(range.upperBound)]
                } else { parts += ["", ""] }
            }
        }
        return parts.map { "\($0.utf8.count):" + $0 }.joined()
    }

    /// A missing or invalid optional file can recover without a metadata change.
    static func canCache(_ preparation: Preparation) -> Bool {
        !preparation.diagnostics.contains { $0.reason == .invalidReferences }
    }

    private struct Supplement {
        let source: PronunciationDictionaryProfile
        let captures: [PronunciationEnrollmentCapture]
        let reserve: PronunciationEnrollmentCapture?
    }

    /// A single persisted donor owns feedback. Never pool partial donors or count a second
    /// occurrence from a recording already used by either side of the calibration.
    private static func supplement(
        _ candidates: [PronunciationDictionaryProfile], read: PronunciationDictionaryStore.CaptureRead,
        label: String, native: [PronunciationEnrollmentCapture], legacyKey: String?
    ) -> Supplement? {
        let needed = 3 - native.count
        func identities(_ capture: PronunciationEnrollmentCapture) -> [UUID] {
            [capture.sourceRecordingID, capture.inspectionID, capture.originalAudioID].compactMap { $0 }
        }
        var used = Set<UUID>()
        for capture in native {
            let ids = identities(capture)
            guard capture.inspectionID != nil, capture.isManualReference || capture.sourceRecordingID != nil,
                  used.isDisjoint(with: ids) else { return nil }
            used.formUnion(ids)
        }
        // Prefer the registered predecessor, regardless of enrollment order. Keep its
        // complete trio when available so calibration can survive an outlying new sample.
        let ordered = candidates.filter { $0.modelKey == legacyKey } + candidates.filter { $0.modelKey != legacyKey }
        for source in ordered where source.label == label {
            let legacy = source.modelKey == legacyKey
            guard legacy || ParakeetSpeechModelCatalog.descriptor(forPronunciationModelKey: source.modelKey) != nil else { continue }
            var selected: [PronunciationEnrollmentCapture] = [], seen = used
            var reserve: PronunciationEnrollmentCapture?
            for capture in read.matchingEnrollments(for: source) {
                let ids = identities(capture)
                guard capture.modelKey == source.modelKey, self.usableDonor(capture, legacyKey: legacyKey), seen.isDisjoint(with: ids) else { continue }
                // Keep just the next independent Parakeet clip in reserve. It consumes
                // no encoder work or contrast slots if the minimum set calibrates.
                if !legacy && selected.count == needed { reserve = capture; break }
                seen.formUnion(ids)
                selected.append(capture)
                if legacy && selected.count == 3 { break }
            }
            if selected.count >= needed { return Supplement(source: source, captures: selected, reserve: reserve) }
        }
        return nil
    }

    @concurrent static func preparedWords(
        _ snapshot: GigaAMDictionaryAcoustics.Snapshot,
        referenceByteLimit: Int = GigaAMEncoderDictionary.maximumReferenceBytes,
        reencode: Reencode? = nil
    ) async throws -> Preparation {
        try Task.checkCancellation()
        guard snapshot.enabled, let read = snapshot.pronunciation else { return .init(words: [], diagnostics: []) }
        guard self.validModelKey(snapshot.modelKey) else { return .init(words: [], diagnostics: [.init(.wrongModel)]) }
        let profiles = read.profiles
        guard (0...GigaAMEncoderDictionary.maximumReferenceBytes).contains(referenceByteLimit),
              profiles.count <= GigaAMEncoderDictionary.maximumTerms, snapshot.entries.count <= 4_096 else {
            return .init(words: [], diagnostics: [.init(.capacityExceeded)])
        }
        let entries = Dictionary(snapshot.entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let native = Dictionary(profiles.map { ($0.dictionaryEntryID, $0) }, uniquingKeysWith: { first, _ in first })
        guard native.count == profiles.count else { return .init(words: [], diagnostics: [.init(.duplicateEntryID)]) }
        let donors = reencode != nil && self.acceptsTransfer(snapshot.modelKey)
            ? Dictionary(grouping: read.transferProfiles, by: \.dictionaryEntryID) : [:]
        let legacyKey = self.legacyReferenceKey(for: snapshot.modelKey)
        // Spend the term and byte budgets on complete native and registered fallback profiles first.
        let complete = profiles.filter { read.matchingEnrollments(for: $0).count >= 3 }.map(\.dictionaryEntryID)
        var seen = Set(complete)
        let remaining = (profiles.map(\.dictionaryEntryID) + snapshot.entries.map(\.id)).filter {
            (native[$0] != nil || donors[$0] != nil) && seen.insert($0).inserted
        }
        var terms: [GigaAMEncoderDictionary.Term] = [], diagnostics: [GigaAMEncoderDictionary.Diagnostic] = []
        var feedback: [UUID: String] = [:], bytes = 0
        var reserves: [UUID: PronunciationEnrollmentCapture] = [:]
        // A failed optional encoding leaves two references. Keep them in spare space
        // only. Complete words and their calibration retries have first claim on it.
        var pending: [(term: GigaAMEncoderDictionary.Term, bytes: Int, key: String, reserve: PronunciationEnrollmentCapture)] = []
        var pendingBytes = 0
        func charge(_ size: Int) {
            bytes += size
            while pendingBytes > referenceByteLimit - bytes, let removed = pending.popLast() {
                pendingBytes -= removed.bytes
                diagnostics.append(.init(.capacityExceeded, removed.term.entryID))
            }
        }
        for id in complete + remaining {
            try Task.checkCancellation()
            guard let entry = entries[id], terms.count < GigaAMEncoderDictionary.maximumTerms else {
                diagnostics.append(.init(entries[id] == nil ? .invalidReferences : .capacityExceeded, id)); continue
            }
            let profile = native[id]
            let captures = profile.map { read.matchingEnrollments(for: $0) } ?? []
            let migrating = profile.map { $0.modelKey != snapshot.modelKey } ?? false
            if let profile {
                let retained = self.retainedCaptures(profile.enrollments)
                guard !migrating || (profile.modelKey == self.legacyReferenceKey(for: snapshot.modelKey) && reencode != nil),
                      profile.label == entry.replacement, profile.hiddenSize == GigaAMEncoderFeatures.dimension,
                      captures.count <= 10, Array(captures.prefix(3)) == Array(retained.prefix(3)),
                      captures == retained.filter({ captures.contains($0) }),
                      captures.prefix(3).allSatisfy({ self.validCapture($0, modelKey: profile.modelKey) }) else {
                    diagnostics.append(.init(.invalidReferences, id)); continue
                }
            }
            let supplement = captures.count < 3 && (profile == nil || !captures.isEmpty) && snapshot.negatives?.blocksTransfer(for: id) != true
                ? self.supplement(donors[id] ?? [], read: read, label: entry.replacement, native: captures, legacyKey: legacyKey) : nil
            guard captures.count >= 3 || supplement != nil, let origin = supplement?.source ?? profile else {
                diagnostics.append(.init(.insufficientReferences, id)); continue
            }
            do {
                var references: [GigaAMEncoderFeatures] = []
                var corrected: [PronunciationEnrollmentCapture] = []
                for (index, capture) in captures.enumerated() {
                    try Task.checkCancellation()
                    do {
                        guard let profile, self.validCapture(capture, modelKey: profile.modelKey), let inspectionID = capture.inspectionID else {
                            throw PronunciationDictionaryStoreError.inconsistentEnrollment
                        }
                        // An incomplete native set previously required no files. A missing file
                        // must only disable this optional transfer, never fail the dictation.
                        let required = index < 3 && supplement == nil
                        let inspection = required ? try read.inspection(for: inspectionID) : try read.optionalInspection(for: inspectionID)
                        guard let inspection else { throw PronunciationDictionaryStoreError.inconsistentEnrollment }
                        let features = try await self.reference(capture: capture, inspection: inspection,
                            snapshot: snapshot, reencode: migrating ? reencode : nil)
                        references.append(features)
                        if capture.sourceRecordingID != nil { corrected.append(capture) }
                    } catch is CancellationError { throw CancellationError() }
                    catch PronunciationDictionaryStoreError.staleEvidence { throw PronunciationDictionaryStoreError.staleEvidence }
                    catch {
                        if index < 3 { throw error }
                        diagnostics.append(.init(.invalidReferences, id))
                    }
                }
                var missingClip = false
                var hasManualReference = captures.contains(where: \.isManualReference)
                if let supplement, let reencode {
                    for capture in supplement.captures {
                        try Task.checkCancellation()
                        do {
                            references.append(try await self.transferredReference(capture, entryID: id, read: read, snapshot: snapshot, reencode: reencode))
                            if capture.isManualReference { hasManualReference = true }
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch PronunciationDictionaryStoreError.staleEvidence {
                            throw PronunciationDictionaryStoreError.staleEvidence
                        } catch {
                            guard !missingClip, supplement.reserve != nil else { throw error }
                            missingClip = true
                        }
                    }
                }
                // Only the verified GigaAM pair may reuse earlier GigaAM veto frames. A Parakeet
                // donor contributes only vetoes collected with the target encoder.
                let feedbackKey = self.feedbackProfileKey(origin, modelKey: snapshot.modelKey)
                var vetoes = [(feedbackKey, snapshot.modelKey)]
                if supplement != nil {
                    if let profile { vetoes.append((self.feedbackProfileKey(profile, modelKey: snapshot.modelKey), snapshot.modelKey)) }
                    // Switching to the preferred donor must not undo a prior rejection of
                    // the same label made with the target encoder and a still-admitted donor.
                    for donor in donors[id] ?? [] where donor.label == entry.replacement {
                        if donor.id != origin.id { vetoes.append((self.feedbackProfileKey(donor, modelKey: snapshot.modelKey), snapshot.modelKey)) }
                        if donor.modelKey == legacyKey { vetoes.append((self.feedbackProfileKey(donor, modelKey: donor.modelKey), donor.modelKey)) }
                    }
                }
                if let profile, migrating { vetoes.append((self.feedbackProfileKey(profile, modelKey: profile.modelKey), profile.modelKey)) }
                var negatives: [GigaAMEncoderFeatures] = []
                for (profileKey, key) in vetoes {
                    for frames in snapshot.negatives?.frames(entryID: id, profileKey: profileKey, modelKey: key) ?? [] {
                        try Task.checkCancellation()
                        guard frames.hiddenSize == GigaAMEncoderFeatures.dimension else {
                            throw PronunciationDictionaryStoreError.inconsistentEnrollment
                        }
                        negatives.append(try GigaAMEncoderFeatures(values: frames.values))
                    }
                }
                // A failed read is retryable even if the surviving pair cannot fit.
                if missingClip { diagnostics.append(.init(.invalidReferences, id)) }
                let size = (references + negatives).reduce(0) { $0 + $1.values.count * MemoryLayout<Float>.size }
                guard size <= referenceByteLimit - bytes else {
                    if supplement != nil { diagnostics.append(.init(.capacityExceeded, id)); continue }
                    return .init(words: [], diagnostics: diagnostics + [.init(.capacityExceeded)])
                }
                // A spelling heard by a different recognizer cannot relax GigaAM's confidence gate.
                let variants = (profile?.enrollments ?? []).compactMap(\.observedText).filter { !$0.isEmpty }
                let term = GigaAMEncoderDictionary.Term(
                    entryID: id,
                    label: entry.replacement,
                    modelKey: snapshot.modelKey,
                    references: references,
                    observedVariants: variants,
                    negatives: negatives,
                    confirmedSpellings: self.confirmedSpellings(corrected, label: entry.replacement),
                    supplemented: supplement != nil,
                    needsSpellingSupport: !hasManualReference
                )
                if missingClip, let reserve = supplement?.reserve {
                    guard size <= referenceByteLimit - bytes - pendingBytes else {
                        diagnostics.append(.init(.capacityExceeded, id)); continue
                    }
                    pending.append((term, size, feedbackKey, reserve))
                    pendingBytes += size
                    continue
                }
                charge(size)
                terms.append(term)
                feedback[id] = feedbackKey
                reserves[id] = supplement?.reserve
            } catch is CancellationError { throw CancellationError() }
            catch PronunciationDictionaryStoreError.staleEvidence { throw PronunciationDictionaryStoreError.staleEvidence }
            catch { diagnostics.append(.init(.invalidReferences, id)) }
        }
        let baseline = try GigaAMEncoderDictionary.calibrate(terms: terms, modelKey: snapshot.modelKey)
        var extras: [UUID: GigaAMEncoderFeatures] = [:]
        // Charge optional work only after every baseline term and its negatives.
        for retry in baseline.retries {
            try Task.checkCancellation()
            let id = retry.term.entryID
            guard let capture = reserves[id], let reencode else { continue }
            let remaining = referenceByteLimit - bytes
            guard remaining >= GigaAMEncoderFeatures.dimension * MemoryLayout<Float>.size else {
                diagnostics.append(.init(.capacityExceeded, id)); continue
            }
            do {
                let extra = try await self.transferredReference(capture, entryID: id, read: read, snapshot: snapshot, reencode: reencode)
                let size = extra.values.count * MemoryLayout<Float>.size
                guard size <= remaining else {
                    diagnostics.append(.init(.capacityExceeded, id)); continue
                }
                charge(size)
                extras[id] = extra
            } catch is CancellationError {
                throw CancellationError()
            } catch PronunciationDictionaryStoreError.staleEvidence {
                throw PronunciationDictionaryStoreError.staleEvidence
            } catch {
                diagnostics.append(.init(.invalidReferences, id))
            }
        }
        // Use the same admitted donor and vetoes. A failed clip cannot count as
        // a manual reference or be cached as evidence on the next dictation.
        var repairs: [GigaAMEncoderDictionary.Term] = []
        if let reencode {
            // Give the first repair a chance to finish before reserving space for
            // later pairs. Otherwise two pairs can fill four slots without a word.
            while !pending.isEmpty {
                try Task.checkCancellation()
                let item = pending.removeFirst()
                pendingBytes -= item.bytes
                let id = item.term.entryID
                let remaining = referenceByteLimit - bytes - item.bytes
                guard terms.count + repairs.count < GigaAMEncoderDictionary.maximumTerms,
                      remaining >= GigaAMEncoderFeatures.dimension * MemoryLayout<Float>.size else {
                    diagnostics.append(.init(.capacityExceeded, id)); continue
                }
                do {
                    let extra = try await self.transferredReference(item.reserve, entryID: id, read: read, snapshot: snapshot, reencode: reencode)
                    let size = extra.values.count * MemoryLayout<Float>.size
                    guard size <= remaining else {
                        diagnostics.append(.init(.capacityExceeded, id)); continue
                    }
                    charge(item.bytes + size)
                    var term = item.term
                    term.references.append(extra)
                    if item.reserve.isManualReference { term.needsSpellingSupport = false }
                    repairs.append(term)
                    feedback[id] = item.key
                } catch is CancellationError {
                    throw CancellationError()
                } catch PronunciationDictionaryStoreError.staleEvidence {
                    throw PronunciationDictionaryStoreError.staleEvidence
                } catch {
                    // Already marked invalid so a later dictation can retry.
                    continue
                }
            }
        }
        let prepared = try GigaAMEncoderDictionary.finish(baseline, extras: extras, repairs: repairs)
        return .init(words: prepared.words, diagnostics: diagnostics + prepared.diagnostics, feedbackProfileKeys: feedback)
    }

    /// Do this once per admitted reference set, never per candidate window.
    /// Require three distinct contextual recordings and an uncommon whole word.
    static func confirmedSpellings(_ captures: [PronunciationEnrollmentCapture], label: String) -> Set<String> {
        #if os(macOS) && canImport(PichiRussianMorphology)
        guard Set(captures.compactMap(\.sourceRecordingID)).count >= 3,
              label.count <= 40, label.allSatisfy(\.isLetter) else { return [] }
        let keys = Set(captures.compactMap { capture -> String? in
            guard capture.sourceRecordingID != nil, let heard = capture.observedText, heard.count <= 80 else { return nil }
            return GigaAMEncoderDictionary.spellingKey(heard)
        })
        return keys.filter { key in
            key.count >= 5 && key.allSatisfy(\.isLetter) && key != label.lowercased() &&
                DictionarySoundalike.matches(key, label) && DictionaryKnownWords.knows(key, names: true) == false
        }
        #else
        return []
        #endif
    }

    /// Keep the latest manual set as fallback, followed by recent distinct
    /// contextual recordings. A recording cannot vote twice in one profile.
    static func retainedCaptures(_ captures: [PronunciationEnrollmentCapture]) -> [PronunciationEnrollmentCapture] {
        let manual = Array(captures.filter { $0.originalAudioID == nil && $0.sourceRecordingID == nil }.suffix(3))
        var seen = Set<UUID>()
        let contextual = captures.reversed().filter { capture in
            guard let id = capture.sourceRecordingID, capture.observedText?.isEmpty == false else { return false }
            return seen.insert(id).inserted
        }
        let legacy = captures.reversed().filter { $0.originalAudioID != nil && $0.sourceRecordingID == nil }
        return manual + Array((contextual + legacy).prefix(10 - manual.count))
    }

    @concurrent static func enrollment(
        samples: [Float], modelKey: String, featureFrames: [DictionaryLearningFeatureFrames], words: [ASRWordTiming],
        focalRange: Range<Int>? = nil
    ) async throws -> PronunciationEnrollmentCapture? {
        try Task.checkCancellation()
        guard self.validModelKey(modelKey), !samples.isEmpty, samples.count <= 240_000,
              !featureFrames.isEmpty, featureFrames.count <= 256,
              samples.allSatisfy(\.isFinite), words.count <= 4_096,
              words.allSatisfy({ $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.start < $0.end &&
                  $0.end <= Double(samples.count) / 16_000 + 0.08 }) else { return nil }
        let timedWords = words.map { DictionaryAudioInspection.Word(text: $0.text, start: $0.start, end: $0.end) }
        guard var range = focalRange ?? DictionaryPronunciationExperiment.wordRange(samples, words: timedWords)
            ?? DictionaryPronunciationExperiment.trimmedRange(samples),
              !range.isEmpty, range.lowerBound >= 0, range.upperBound <= samples.count else { return nil }
        if focalRange == nil {
            // A live recording need not end on the encoder's 40 ms clock. Its
            // final incomplete analysis frame can be absent while ASR succeeds.
            // Only an implicit cut may omit that uncovered tail. Original PCM
            // stays intact and explicit corrections retain their exact bounds.
            let coveredEnd = featureFrames.compactMap { window -> Double? in
                let frames = window.frames
                guard frames.offset.isFinite, frames.frameDuration == GigaAMEncoderFeatures.frameDuration,
                      frames.hiddenSize == GigaAMEncoderFeatures.dimension, frames.count > 0 else { return nil }
                return frames.offset + Double(frames.count) * frames.frameDuration
            }.max()
            if let coveredEnd, coveredEnd.isFinite, coveredEnd >= 0,
               coveredEnd < Double(samples.count) / 16_000 {
                let coveredSamples = Int((coveredEnd * 16_000).rounded(.down))
                let shortage = samples.count - coveredSamples
                if (1...640).contains(shortage), range.upperBound > coveredSamples {
                    guard range.lowerBound < coveredSamples else { return nil }
                    range = range.lowerBound..<coveredSamples
                }
            }
        }
        do {
            guard let cut = try self.focalFeatures(featureFrames, sampleCount: samples.count, range: range),
                  let mean = cut.features.meanL2 else { return nil }
            let inspection = DictionaryAudioInspection(samples: samples, recordedSampleCount: samples.count,
                frames: [cut.frames], words: words.map { .init(text: $0.text, start: $0.start, end: $0.end) },
                selectedStart: Double(range.lowerBound) / 16_000, selectedEnd: Double(range.upperBound) / 16_000)
            guard inspection.isValid else { return nil }
            try Task.checkCancellation()
            return .init(values: mean, sourceFrameCount: cut.features.frameCount, modelKey: modelKey,
                extractorVersion: GigaAMEncoderFeatures.extractorVersion, capturedAt: Date(), pendingInspection: inspection)
        } catch is CancellationError { throw CancellationError() }
        catch { return nil }
    }

    @concurrent static func validate(
        captures: [PronunciationEnrollmentCapture], modelKey: String, store: PronunciationDictionaryStore
    ) async throws -> Bool {
        try Task.checkCancellation()
        guard self.validModelKey(modelKey), captures.count <= 32,
              captures.allSatisfy({ self.validCapture($0, modelKey: modelKey) }) else { return false }
        let active = GigaAMDictionaryAcoustics.activeCaptures(captures)
        guard active.count == 3 else { return false }
        do {
            var references: [GigaAMEncoderFeatures] = []
            for capture in active {
                try Task.checkCancellation()
                let inspection: DictionaryAudioInspection
                if let pending = capture.pendingInspection { inspection = pending }
                else if let id = capture.inspectionID { inspection = try await store.inspection(for: id) }
                else { return false }
                guard let features = try self.features(capture: capture, inspection: inspection) else { return false }
                references.append(features)
            }
            try Task.checkCancellation()
            return try GigaAMAcousticMatcher.calibrateEncoder(references: references) != nil
        } catch is CancellationError { throw CancellationError() }
        catch { return false }
    }

    private static func validCapture(_ capture: PronunciationEnrollmentCapture, modelKey: String) -> Bool {
        capture.modelKey == modelKey && capture.extractorVersion == GigaAMEncoderFeatures.extractorVersion &&
            capture.values.count == GigaAMEncoderFeatures.dimension && capture.values.allSatisfy(\.isFinite) &&
            capture.values.contains(where: { abs($0) > 1e-8 }) && (1...GigaAMEncoderFeatures.maximumFrames).contains(capture.sourceFrameCount)
    }

    private static func reference(capture: PronunciationEnrollmentCapture, inspection: DictionaryAudioInspection,
                                  snapshot: GigaAMDictionaryAcoustics.Snapshot, reencode: Reencode?) async throws -> GigaAMEncoderFeatures {
        guard let reencode else {
            guard let stored = try self.features(capture: capture, inspection: inspection) else {
                throw PronunciationDictionaryStoreError.inconsistentEnrollment
            }
            return stored
        }
        guard let range = self.selectedRange(inspection) else { throw PronunciationDictionaryStoreError.inconsistentEnrollment }
        return try await self.reencodedReference(inspection.samples, range: range, snapshot: snapshot, reencode: reencode)
    }

    private static func transferredReference(
        _ capture: PronunciationEnrollmentCapture, entryID: UUID, read: PronunciationDictionaryStore.CaptureRead,
        snapshot: GigaAMDictionaryAcoustics.Snapshot, reencode: Reencode
    ) async throws -> GigaAMEncoderFeatures {
        let samples: [Float], range: Range<Int>
        if let id = capture.inspectionID {
            let inspection = try read.inspection(for: id)
            guard let selected = self.selectedRange(inspection) else { throw PronunciationDictionaryStoreError.inconsistentEnrollment }
            samples = Array(inspection.samples.prefix(inspection.recordedSampleCount))
            range = selected
        } else {
            // The store validates the recording and returns only its persisted focal PCM.
            samples = try read.originalAudioSamples(for: capture, entryID: entryID)
            range = samples.indices
        }
        if !capture.isManualReference, capture.sourceFocalRange?.count != range.count {
            throw PronunciationDictionaryStoreError.inconsistentEnrollment
        }
        return try await self.reencodedReference(samples, range: range, snapshot: snapshot, reencode: reencode)
    }

    private static func reencodedReference(
        _ samples: [Float], range: Range<Int>, snapshot: GigaAMDictionaryAcoustics.Snapshot, reencode: Reencode
    ) async throws -> GigaAMEncoderFeatures {
        func requireOpenLease() throws {
            try Task.checkCancellation()
            guard snapshot.pronunciation?.isOpen == true, snapshot.negatives?.isOpen != false else {
                throw PronunciationDictionaryStoreError.staleEvidence
            }
        }
        try requireOpenLease()
        guard !samples.isEmpty, samples.count <= 240_000 else { throw PronunciationDictionaryStoreError.inconsistentEnrollment }
        // A valid legacy cut can include the final partial 40 ms encoder stride.
        // Core ML's uncentered 320-sample STFT (hop 160) may otherwise omit it.
        // Complete that analysis frame with silence, retaining the exact original cut.
        let melFrames = (max(320, samples.count) - 320) / 160 + 1
        let coveredEnd = ((melFrames + 3) / 4) * 640
        let missing = range.upperBound > coveredEnd ? (640 - samples.count % 640) % 640 : 0
        let input = missing == 0 ? samples : samples + [Float](repeating: 0, count: missing)
        let extracted: [DictionaryLearningFeatureFrames]
        do {
            extracted = try await reencode(input)
        } catch {
            // An encoder may throw its own error as its task or profile closes.
            // Do not let an optional retry turn either event into a missing clip.
            try requireOpenLease()
            throw error
        }
        try requireOpenLease()
        guard let cut = try self.focalFeatures(extracted, sampleCount: samples.count, range: range) else {
            throw PronunciationDictionaryStoreError.inconsistentEnrollment
        }
        return cut.features
    }

    private static func selectedRange(_ inspection: DictionaryAudioInspection) -> Range<Int>? {
        guard inspection.isValid, inspection.frames.count == 1,
              inspection.selectedEnd <= inspection.duration + 1e-9 else { return nil }
        // An exact sample offset saved in seconds can multiply back to a value one
        // ULP below the integer. Preserve its original count, including at 2002/16000.
        func sample(_ seconds: Double, rounding: FloatingPointRoundingRule) -> Int {
            let offset = seconds * 16_000
            let nearest = offset.rounded()
            return Int(nearest / 16_000 == seconds ? nearest : offset.rounded(rounding))
        }
        let start = sample(inspection.selectedStart, rounding: .down)
        let end = min(inspection.recordedSampleCount, sample(inspection.selectedEnd, rounding: .up))
        return start < end ? start..<end : nil
    }

    private static func features(capture: PronunciationEnrollmentCapture, inspection: DictionaryAudioInspection) throws -> GigaAMEncoderFeatures? {
        guard let range = self.selectedRange(inspection) else { return nil }
        guard let cut = try self.focalFeatures(inspection.frames.map {
            DictionaryLearningFeatureFrames(extractorVersion: capture.extractorVersion ?? "", frames: $0)
        }, sampleCount: inspection.samples.count, range: range), cut.features.frameCount == capture.sourceFrameCount else { return nil }
        return cut.features
    }

    private static func focalFeatures(
        _ windows: [DictionaryLearningFeatureFrames], sampleCount: Int, range: Range<Int>
    ) throws -> (features: GigaAMEncoderFeatures, frames: DictionaryAudioInspection.Frames)? {
        guard !windows.isEmpty, windows.count <= 256, !range.isEmpty, range.lowerBound >= 0, range.upperBound <= sampleCount else { return nil }
        let duration = Double(sampleCount) / 16_000, start = Double(range.lowerBound) / 16_000, end = Double(range.upperBound) / 16_000
        var remainingBytes = DictionaryLearningRecording.maximumFeatureBytes
        var best: (frames: DictionaryAudioInspection.Frames, balanced: Double, total: Double)?
        for window in windows {
            try Task.checkCancellation()
            let frames = window.frames
            guard window.extractorVersion == GigaAMEncoderFeatures.extractorVersion,
                  frames.hiddenSize == GigaAMEncoderFeatures.dimension, frames.frameDuration == GigaAMEncoderFeatures.frameDuration,
                  frames.offset.isFinite, frames.offset >= 0, frames.offset < duration, !frames.values.isEmpty,
                  frames.values.count % GigaAMEncoderFeatures.dimension == 0,
                  frames.values.count <= remainingBytes / MemoryLayout<Float>.size,
                  frames.offset + Double(frames.count - 1) * frames.frameDuration < duration + 1e-9,
                  frames.values.allSatisfy(\.isFinite) else { return nil }
            remainingBytes -= frames.values.count * MemoryLayout<Float>.size
            let frameEnd = frames.offset + Double(frames.count) * frames.frameDuration
            guard frames.offset <= start + 1e-9, frameEnd >= end - 1e-9 else { continue }
            let left = max(0, start - frames.offset), right = max(0, min(frameEnd, duration) - end)
            let balanced = min(left, right), total = left + right
            if let prior = best, balanced < prior.balanced - 1e-9 ||
                (abs(balanced - prior.balanced) <= 1e-9 && total <= prior.total + 1e-9) { continue }
            best = (frames, balanced, total)
        }
        guard let source = best?.frames else { return nil }
        let lower = max(0, Int(floor((start - source.offset) / source.frameDuration + 1e-8)))
        let upper = min(source.count, Int(ceil((end - source.offset) / source.frameDuration - 1e-8)))
        guard lower < upper, upper - lower <= GigaAMEncoderFeatures.maximumFrames else { return nil }
        let features = try GigaAMEncoderFeatures(values: Array(source.values[
            (lower * GigaAMEncoderFeatures.dimension)..<(upper * GigaAMEncoderFeatures.dimension)]))
        return (features, .init(offset: source.offset + Double(lower) * source.frameDuration,
            frameDuration: source.frameDuration, hiddenSize: source.hiddenSize, values: features.values))
    }
}
