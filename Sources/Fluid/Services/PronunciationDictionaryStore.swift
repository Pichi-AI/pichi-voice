import Foundation

nonisolated struct PronunciationEnrollmentCapture: Codable, Equatable {
    let values: [Float]
    let sourceFrameCount: Int
    let modelKey: String
    // The correction ID survives retries. The original v1 wire key always
    // names the file, including when an existing correction gets a new clip.
    var originalAudioID: UUID? {
        get { self.audioFileID.flatMap { self.approvalID ?? $0 } }
        set {
            self.audioFileID = newValue
            self.approvalID = nil
        }
    }
    var audioFileID: UUID?
    var approvalID: UUID?
    var observedText: String?
    var sourceRecordingID: UUID?
    var sourceFocalRange: Range<Int>?
    var extractorVersion: String?
    var capturedAt: Date? = nil
    var inspectionID: UUID?
    // nil identifies legacy enrollment; an empty vector is invalid.
    // swiftlint:disable:next discouraged_optional_collection
    var edgeEmbedding: [Float]?
    var edgeFrameCount: Int?
    /// Only held until the profile save. Large evidence is stored separately on disk.
    var pendingInspection: DictionaryAudioInspection? = nil

    // A correction used to start voice training can carry its audio in the
    // inspection alone. Its source recording still identifies it as contextual.
    var isManualReference: Bool { self.originalAudioID == nil && self.sourceRecordingID == nil }

    private enum CodingKeys: String, CodingKey {
        case values, sourceFrameCount, modelKey, observedText
        case audioFileID = "originalAudioID"
        case approvalID
        case sourceRecordingID, sourceFocalRange, extractorVersion, capturedAt, inspectionID, edgeEmbedding, edgeFrameCount
    }
}

// Keep the source initializer for callers that attach an existing recording.
// New captures without an audio file use the synthesized memberwise initializer.
extension PronunciationEnrollmentCapture {
    init(
        values: [Float],
        sourceFrameCount: Int,
        modelKey: String,
        originalAudioID: UUID?,
        observedText: String? = nil,
        sourceRecordingID: UUID? = nil,
        sourceFocalRange: Range<Int>? = nil,
        extractorVersion: String? = nil,
        capturedAt: Date? = nil,
        inspectionID: UUID? = nil
    ) {
        self.init(
            values: values,
            sourceFrameCount: sourceFrameCount,
            modelKey: modelKey,
            audioFileID: originalAudioID,
            observedText: observedText,
            sourceRecordingID: sourceRecordingID,
            sourceFocalRange: sourceFocalRange,
            extractorVersion: extractorVersion,
            capturedAt: capturedAt,
            inspectionID: inspectionID
        )
    }
}

nonisolated struct PronunciationDictionaryProfile: Codable, Equatable, Identifiable {
    let dictionaryEntryID: UUID
    var label: String
    let modelKey: String
    let hiddenSize: Int
    var enrollments: [PronunciationEnrollmentCapture]
    var automaticMatchingEnabled: Bool? = nil
    var matchThreshold: Float? = nil

    var hasOriginalAudio: Bool {
        self.enrollments.contains { $0.originalAudioID != nil }
    }

    var isEligibleForMatching: Bool {
        (self.enrollments.count >= 3 || self.hasOriginalAudio) && self.enrollments.count <= 10 &&
            Self.hasConsistentFeatures(self.enrollments, modelKey: self.modelKey, hiddenSize: self.hiddenSize)
    }

    /// Storage validates feature shape and provenance without interpreting a provider's recipe.
    /// The matching adapter additionally validates its exact extractor version and model key.
    static func hasConsistentFeatures(_ captures: [PronunciationEnrollmentCapture], modelKey: String, hiddenSize: Int) -> Bool {
        guard !modelKey.isEmpty, (1...2048).contains(hiddenSize), !captures.isEmpty,
              captures.allSatisfy({
                  $0.modelKey == modelKey && $0.values.count == hiddenSize &&
                      $0.values.allSatisfy(\.isFinite) && $0.sourceFrameCount > 0
              }) else { return false }
        let versions = Set(captures.compactMap(\.extractorVersion))
        return versions.count <= 1 && versions.allSatisfy {
            !$0.isEmpty && $0.utf8.count <= 128 &&
                $0.unicodeScalars.allSatisfy { $0.isASCII && !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.controlCharacters.contains($0) }
        }
    }

    var hasTemporalRecordings: Bool {
        self.matchingEnrollments.count >= 3 && self.matchingEnrollments.allSatisfy {
            $0.inspectionID != nil || $0.originalAudioID != nil
        }
    }

    /// Keep stored history chronological while a deliberate re-recording selects
    /// the latest manual references. Reordering history would break future eviction.
    var matchingEnrollments: [PronunciationEnrollmentCapture] {
        PronunciationDictionaryStore.matchingEnrollments(self.enrollments)
    }

    static func identity(entryID: UUID, modelKey: String) -> String {
        "\(entryID.uuidString):\(modelKey)"
    }

    var id: String { Self.identity(entryID: self.dictionaryEntryID, modelKey: self.modelKey) }
}

nonisolated enum PronunciationDictionaryStoreError: LocalizedError, Equatable {
    case inconsistentEnrollment
    case staleEvidence
    case outdatedModelRevision

    var errorDescription: String? {
        switch self {
        case .staleEvidence:
            AppLocalization.text("The dictionary entry changed before audio learning finished.")
        case .inconsistentEnrollment:
            AppLocalization.text("Pronunciation samples must use the same model and embedding size.")
        case .outdatedModelRevision:
            AppLocalization.text("These pronunciation recordings use an older voice model. Retrain this word by voice. Your custom words and text corrections remain saved.")
        }
    }
}

actor PronunciationDictionaryStore {
    nonisolated static let didChangeNotification = Notification.Name("PronunciationDictionaryStoreDidChange")
    private static let cache = PrivateProfileStoreCache<PronunciationDictionaryStore>()
    static var shared: PronunciationDictionaryStore {
        cache.value { profile in PronunciationDictionaryStore(
            fileURL: profile.rootDirectory.appendingPathComponent("pronunciation-dictionary-v1.json"), profile: profile) }
    }

    private struct Document: Codable {
        let version: Int
        var profiles: [PronunciationDictionaryProfile]
    }

    // A single pending change can displace the replaced sample and one
    // enrollment at the history limit. Retain only their bounded evidence.
    private struct PendingLearning {
        let evidenceID: UUID
        let publicationID: UUID?
        let previous: PronunciationDictionaryProfile?
        /// Taken out of another word by the same write; a rejected publication puts it back.
        var replaced: ReplacedSample?
        var files: [URL: Data] = [:]
        var metadataInode: UInt64?
    }

    private struct ReplacedSample {
        var profile: PronunciationDictionaryProfile
        let profileIndex: Int
        let capture: PronunciationEnrollmentCapture
        let captureIndex: Int
    }

    private var pendingLearning: PendingLearning?
    private let fileURL: URL
    private var document: Document?
    private var loadedMetadataInode: UInt64?
    private var metadataReadFailed = false
    // Separate workers may own different actors for the same profile. Only
    // serialize the final compare and write, never callbacks or audio encoding.
    private static let publicationLock = NSLock()
    private var revisions: [UUID: UUID] = [:]
    private var replacementGeneration = UUID()

    private let profile: PrivateProfileSnapshot?
    private var retired = false
    private var canAccess: Bool { !self.retired && self.profile.map(PrivateProfileStorage.isReadable) != false }

    /// Only a provider admitted while this exact profile is visible receives this
    /// bounded read lease. Ordinary store/UI reads still require current visibility.
    final nonisolated class CaptureRead: @unchecked Sendable {
        let profile: PrivateProfileSnapshot
        /// Shared matching is best-effort within the unchanged capture reference budget.
        let omittedSharedProfileCount: Int
        private let leaseID: UUID
        private let lock = NSLock()
        private var selectedProfiles: [PronunciationDictionaryProfile]
        private var donors: [PronunciationDictionaryProfile]
        private var inspections: [UUID: DictionaryCaptureEvidenceFile]
        private var originals: [UUID: DictionaryCaptureEvidenceFile]
        private var selectedReferences: [String: [PronunciationEnrollmentCapture]]
        private var closed = false

        var isOpen: Bool {
            self.lock.lock(); defer { self.lock.unlock() }
            return !self.closed
        }

        fileprivate init(profile: PrivateProfileSnapshot, leaseID: UUID,
                         profiles: [PronunciationDictionaryProfile], omittedSharedProfileCount: Int = 0,
                         donors: [PronunciationDictionaryProfile] = [],
                         inspections: [UUID: DictionaryCaptureEvidenceFile],
                         originals: [UUID: DictionaryCaptureEvidenceFile],
                         selectedReferences: [String: [PronunciationEnrollmentCapture]]) {
            self.profile = profile
            self.omittedSharedProfileCount = omittedSharedProfileCount
            self.leaseID = leaseID
            self.selectedProfiles = profiles
            self.donors = donors
            self.inspections = inspections
            self.originals = originals
            self.selectedReferences = selectedReferences
        }

        var profiles: [PronunciationDictionaryProfile] {
            self.lock.lock(); defer { self.lock.unlock() }
            return self.closed ? [] : self.selectedProfiles
        }

        /// A donor's stored features belong to another encoder. Only its
        /// admitted audio may be used, after encoding for this attempt.
        var transferProfiles: [PronunciationDictionaryProfile] {
            self.lock.lock(); defer { self.lock.unlock() }
            return self.closed ? [] : self.donors
        }

        func matchingEnrollments(for profile: PronunciationDictionaryProfile) -> [PronunciationEnrollmentCapture] {
            self.lock.lock(); defer { self.lock.unlock() }
            return self.closed ? [] : self.selectedReferences[profile.id] ?? []
        }

        func inspection(for id: UUID) throws -> DictionaryAudioInspection {
            self.lock.lock(); defer { self.lock.unlock() }
            guard !self.closed, let file = self.inspections[id] else {
                throw PronunciationDictionaryStoreError.staleEvidence
            }
            return try file.read { data in
                let value = try PropertyListDecoder().decode(DictionaryAudioInspection.self, from: data)
                guard value.isValid else { throw PronunciationDictionaryStoreError.inconsistentEnrollment }
                return value
            }
        }

        /// Optional learned evidence may be absent or corrupt. A closed lease or
        /// cancelled task remains an error and cannot be downgraded to a miss.
        func optionalInspection(for id: UUID) throws -> DictionaryAudioInspection? {
            self.lock.lock(); defer { self.lock.unlock() }
            guard !self.closed else { throw PronunciationDictionaryStoreError.staleEvidence }
            guard let file = self.inspections[id] else { return nil }
            do {
                return try file.read { data in
                    let value = try PropertyListDecoder().decode(DictionaryAudioInspection.self, from: data)
                    guard value.isValid else { throw PronunciationDictionaryStoreError.inconsistentEnrollment }
                    return value
                }
            } catch is CancellationError { throw CancellationError() }
            catch PronunciationDictionaryStoreError.staleEvidence { throw PronunciationDictionaryStoreError.staleEvidence }
            catch { return nil }
        }

        func originalAudioSamples(for capture: PronunciationEnrollmentCapture, entryID: UUID) throws -> [Float] {
            self.lock.lock(); defer { self.lock.unlock() }
            guard !self.closed, let id = capture.audioFileID, let file = self.originals[id],
                  self.selectedReferences[PronunciationDictionaryProfile.identity(entryID: entryID, modelKey: capture.modelKey)]?.contains(capture) == true
            else { throw PronunciationDictionaryStoreError.staleEvidence }
            return try file.read { try PronunciationDictionaryStore.decodeOriginalAudio($0, capture: capture, entryID: entryID) }
        }

        func close(leaseID: UUID) {
            self.lock.lock(); defer { self.lock.unlock() }
            guard self.leaseID == leaseID else { return }
            self.closeFiles()
        }

        private func closeFiles() {
            self.closed = true
            for file in self.inspections.values { file.close() }
            for file in self.originals.values { file.close() }
            self.inspections.removeAll()
            self.originals.removeAll()
            self.selectedProfiles.removeAll()
            self.donors.removeAll()
            self.selectedReferences.removeAll()
        }

        deinit { self.closeFiles() }
    }

    /// Prefer a deliberate manual set, then recent corrections from distinct
    /// recordings. Sharing an inspection or an original cannot add another vote.
    nonisolated static func transferCaptures(_ profile: PronunciationDictionaryProfile) -> [PronunciationEnrollmentCapture] {
        let captures = profile.enrollments
        guard (1...10).contains(captures.count) else { return [] }
        let manual = captures.filter { $0.isManualReference && $0.inspectionID != nil }.suffix(3)
        let contextual = captures.reversed().filter {
            $0.sourceRecordingID != nil && $0.observedText?.isEmpty == false &&
                ($0.inspectionID != nil || $0.originalAudioID != nil)
        }
        var used = Set<UUID>()
        return (Array(manual) + contextual).filter { item in
            let ids = [item.inspectionID, item.originalAudioID, item.sourceRecordingID].compactMap { $0 }
            guard used.isDisjoint(with: ids) else { return false }
            used.formUnion(ids)
            return true
        }
    }

    /// Mandatory exact-model reads preserve their original 128-profile capacity. Shared-family
    /// expansion is optional: 128 words / 1024 candidates total, adding no variant beyond eight
    /// candidates per word while leaving the original exact list untouched. The same 384 unique
    /// references and 16 MB metadata limits remain in force. Invalid, unavailable or
    /// excess optional candidates are omitted before the immutable snapshot is created. One
    /// fallback per otherwise unrepresented word precedes extra variants for an admitted word.
    nonisolated func admitCaptureRead(
        leaseID: UUID,
        modelKey: String,
        entryIDs: Set<UUID>,
        fallbackModelKey: String? = nil,
        includingSharedFamilies: Bool = false,
        maximumReferencesPerProfile: Int = 3,
        referenceSelection: @Sendable (PronunciationDictionaryProfile) -> [PronunciationEnrollmentCapture] = { $0.matchingEnrollments },
        transfer: (@Sendable (PronunciationDictionaryProfile) -> [PronunciationEnrollmentCapture])? = nil
    ) throws -> CaptureRead {
        try Task.checkCancellation()
        guard (3...10).contains(maximumReferencesPerProfile) else {
            throw PronunciationDictionaryStoreError.inconsistentEnrollment
        }
        guard let profile = self.profile, PrivateProfileStorage.isReadable(profile),
              PrivateProfileStorage.acceptsNewWork else { throw PronunciationDictionaryStoreError.staleEvidence }
        var exact: [PronunciationDictionaryProfile] = []
        var shared: [PronunciationDictionaryProfile] = []
        var sharedCandidateCount = 0
        var candidates: [(PronunciationDictionaryProfile, [PronunciationEnrollmentCapture])] = []
        if let metadata = try DictionaryCaptureEvidenceFile(url: self.fileURL, maximumBytes: 16_000_000, profile: profile) {
            defer { metadata.close() }
            let selection = try metadata.read { data in
                let document = try JSONDecoder().decode(Document.self, from: data)
                guard document.version == 1 else { throw PronunciationDictionaryStoreError.inconsistentEnrollment }
                func isValid(_ item: PronunciationDictionaryProfile) -> Bool {
                    item.enrollments.count <= 10 && PronunciationDictionaryProfile.hasConsistentFeatures(
                        item.enrollments, modelKey: item.modelKey, hiddenSize: item.hiddenSize
                    )
                }
                let exact = document.profiles.filter { $0.modelKey == modelKey && entryIDs.contains($0.dictionaryEntryID) }
                guard exact.count <= 128, exact.allSatisfy(isValid) else {
                    throw PronunciationDictionaryStoreError.inconsistentEnrollment
                }
                var selectedEntries = Set(exact.map(\.dictionaryEntryID))
                var candidatesPerEntry = Dictionary(grouping: exact, by: \.dictionaryEntryID).mapValues(\.count)
                var selectedIDs = Set(exact.map(\.id))
                var shared: [PronunciationDictionaryProfile] = []
                var candidateCount = 0
                if includingSharedFamilies || fallbackModelKey != nil {
                    for item in document.profiles where item.modelKey != modelKey && entryIDs.contains(item.dictionaryEntryID) {
                        // A provider may recover an older artifact's saved recordings only
                        // for entries which have no profile under the current artifact.
                        let fallback = item.modelKey == fallbackModelKey && !selectedEntries.contains(item.dictionaryEntryID)
                        guard fallback || (includingSharedFamilies &&
                            ParakeetSpeechModelCatalog.sharesPronunciationFamily(item.modelKey, with: modelKey)) else { continue }
                        try Task.checkCancellation()
                        candidateCount += 1
                        guard isValid(item), item.isEligibleForMatching, exact.count + shared.count < 1024,
                              (candidatesPerEntry[item.dictionaryEntryID] ?? 0) < 8,
                              selectedEntries.contains(item.dictionaryEntryID) || selectedEntries.count < 128,
                              selectedIDs.insert(item.id).inserted else { continue }
                        selectedEntries.insert(item.dictionaryEntryID)
                        candidatesPerEntry[item.dictionaryEntryID, default: 0] += 1
                        shared.append(item)
                    }
                }
                // Select from the same metadata read. Cross-model candidates
                // cannot displace any native or compatible-family references.
                if let transfer {
                    for item in document.profiles where item.modelKey != modelKey && entryIDs.contains(item.dictionaryEntryID) {
                        try Task.checkCancellation()
                        guard selectedIDs.count < 1024 else { break }
                        guard !selectedIDs.contains(item.id), (candidatesPerEntry[item.dictionaryEntryID] ?? 0) < 8,
                              selectedEntries.contains(item.dictionaryEntryID) || selectedEntries.count < 128,
                              isValid(item) else { continue }
                        let requested = transfer(item)
                        guard !requested.isEmpty, requested.count <= 10 else { continue }
                        let valid = Self.transferCaptures(item)
                        guard requested == valid.filter({ requested.contains($0) }) else { continue }
                        selectedIDs.insert(item.id)
                        selectedEntries.insert(item.dictionaryEntryID)
                        candidatesPerEntry[item.dictionaryEntryID, default: 0] += 1
                        candidates.append((item, requested))
                    }
                }
                return (exact, shared, candidateCount)
            }
            exact = selection.0; shared = selection.1; sharedCandidateCount = selection.2
        }
        var inspections: [UUID: DictionaryCaptureEvidenceFile] = [:]
        var originals: [UUID: DictionaryCaptureEvidenceFile] = [:]
        var selectedReferences: [String: [PronunciationEnrollmentCapture]] = [:]
        var transferred = false
        defer {
            if !transferred {
                for file in inspections.values { file.close() }
                for file in originals.values { file.close() }
            }
        }
        func pinReferences(_ selected: PronunciationDictionaryProfile, captures: [PronunciationEnrollmentCapture], optional: Bool, append: Bool = false) throws -> Bool {
            try Task.checkCancellation()
            guard captures.allSatisfy({ selected.enrollments.contains($0) }) else {
                if optional { return false }
                throw PronunciationDictionaryStoreError.inconsistentEnrollment
            }
            let neededInspections = Set(captures.compactMap(\.inspectionID)).subtracting(inspections.keys)
            let neededOriginals = Set(captures.filter { $0.inspectionID == nil }.compactMap(\.audioFileID)).subtracting(originals.keys)
            guard inspections.count + originals.count + neededInspections.count + neededOriginals.count <= 384 else {
                if optional { return false }
                throw PronunciationDictionaryStoreError.inconsistentEnrollment
            }
            var addedInspections: [UUID: DictionaryCaptureEvidenceFile] = [:]
            var addedOriginals: [UUID: DictionaryCaptureEvidenceFile] = [:]
            var committed = false
            defer {
                if !committed {
                    for file in addedInspections.values { file.close() }
                    for file in addedOriginals.values { file.close() }
                }
            }
            for capture in captures {
                if let id = capture.inspectionID, inspections[id] == nil, addedInspections[id] == nil {
                    if let file = try DictionaryCaptureEvidenceFile(url: self.inspectionURL(id), maximumBytes: 24_000_000, profile: profile) {
                        addedInspections[id] = file
                    } else if optional { return false }
                } else if capture.inspectionID == nil, let id = capture.audioFileID,
                          originals[id] == nil, addedOriginals[id] == nil
                {
                    if let file = try DictionaryCaptureEvidenceFile(url: self.audioURL(id), maximumBytes: 2_000_000, profile: profile) {
                        addedOriginals[id] = file
                    } else if optional { return false }
                }
            }
            for (id, file) in addedInspections { inspections[id] = file }
            for (id, file) in addedOriginals { originals[id] = file }
            if append { selectedReferences[selected.id, default: []] += captures }
            else { selectedReferences[selected.id] = captures }
            committed = true
            return true
        }
        var deferredExtras: [(PronunciationDictionaryProfile, [PronunciationEnrollmentCapture])] = []
        for selected in exact {
            let captures = referenceSelection(selected)
            guard captures.count <= maximumReferencesPerProfile, captures.allSatisfy({ selected.enrollments.contains($0) }) else {
                throw PronunciationDictionaryStoreError.inconsistentEnrollment
            }
            deferredExtras.append((selected, captures))
            _ = try pinReferences(selected, captures: Array(captures.prefix(3)), optional: false)
        }
        var profiles = exact
        var admittedEntries = Set(exact.map(\.dictionaryEntryID))
        var attempted = Set<Int>()
        func admitOptional(_ index: Int) throws {
            attempted.insert(index)
            do {
                let candidate = shared[index]
                let captures = referenceSelection(candidate)
                guard captures.count <= maximumReferencesPerProfile else { return }
                let isFallback = candidate.modelKey == fallbackModelKey
                let baseline = isFallback ? Array(captures.prefix(3)) : captures
                guard try pinReferences(candidate, captures: baseline, optional: true) else { return }
                profiles.append(candidate)
                admittedEntries.insert(candidate.dictionaryEntryID)
                if isFallback { deferredExtras.append((candidate, captures)) }
            } catch is CancellationError { throw CancellationError() }
            catch { /* An optional family reference cannot invalidate the mandatory exact snapshot. */ }
        }
        for index in shared.indices where !admittedEntries.contains(shared[index].dictionaryEntryID) {
            try admitOptional(index)
        }
        for index in shared.indices where !attempted.contains(index) { try admitOptional(index) }
        // Pin the baselines for all exact and admitted fallback profiles before any extras.
        // Admit extras individually so a missing file or full budget cannot
        // prevent a different profile's baseline from being captured.
        for (selected, captures) in deferredExtras {
            for capture in captures.dropFirst(3) {
                do { _ = try pinReferences(selected, captures: [capture], optional: true, append: true) }
                catch is CancellationError { throw CancellationError() }
                catch PronunciationDictionaryStoreError.staleEvidence { throw PronunciationDictionaryStoreError.staleEvidence }
                catch { /* Unusable optional evidence never blocks dictation. */ }
            }
        }
        // Reserve each donor's first three independent samples before extras.
        // A missing optional clip must not invalidate another word or dictation.
        for range in [0..<3, 3..<10] {
            for (donor, captures) in candidates {
                for capture in captures[range.clamped(to: captures.indices)] {
                    do {
                        _ = try pinReferences(donor, captures: [capture], optional: true, append: true)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch PronunciationDictionaryStoreError.staleEvidence {
                        throw PronunciationDictionaryStoreError.staleEvidence
                    } catch { continue }
                }
            }
        }
        let donors = candidates.compactMap { selectedReferences[$0.0.id] == nil ? nil : $0.0 }
        guard PrivateProfileStorage.isReadable(profile), PrivateProfileStorage.acceptsNewWork else {
            throw PronunciationDictionaryStoreError.staleEvidence
        }
        try Task.checkCancellation()
        let result = CaptureRead(
            profile: profile,
            leaseID: leaseID,
            profiles: profiles,
            omittedSharedProfileCount: sharedCandidateCount - (profiles.count - exact.count),
            donors: donors,
            inspections: inspections,
            originals: originals,
            selectedReferences: selectedReferences
        )
        transferred = true
        return result
    }

    init(fileManager: FileManager = .default) {
        let profile = PrivateProfileStorage.current
        self.profile = profile
        self.fileURL = profile.rootDirectory.appendingPathComponent("pronunciation-dictionary-v1.json")
    }

    init(fileURL: URL, profile: PrivateProfileSnapshot? = nil) {
        self.fileURL = fileURL
        self.profile = profile
    }

    /// Actor serialization joins synchronous disk operations before retirement returns.
    func prepareForProfileTransition() {
        self.retired = true
        self.discardSnapshot()
    }

    private func discardSnapshot() {
        self.loadedMetadataInode = nil
        self.metadataReadFailed = false
        self.pendingLearning = nil
        self.document = nil
        self.revisions.removeAll()
        self.replacementGeneration = UUID()
    }

    private func requireAccess() throws {
        guard self.canAccess else { throw PronunciationDictionaryStoreError.staleEvidence }
    }

    func allProfiles() -> [PronunciationDictionaryProfile] {
        guard self.canAccess else { return [] }
        self.loadIfNeeded()
        return self.document?.profiles ?? []
    }

    func profiles(modelKey: String) -> [PronunciationDictionaryProfile] {
        guard self.canAccess else { return [] }
        self.loadIfNeeded()
        return self.document?.profiles.filter { $0.modelKey == modelKey } ?? []
    }

    /// Read-only family fallback. Keep checkpoint identities and stored recordings intact.
    /// One profile per word prevents another model's version competing with its own word.
    func sharedProfiles(modelKey: String, hiddenSize: Int?) -> [PronunciationDictionaryProfile] {
        guard self.canAccess else { return [] }
        self.loadIfNeeded()
        return Self.selectSharedProfiles(self.document?.profiles ?? [], modelKey: modelKey, hiddenSize: hiddenSize)
    }

    nonisolated static func selectSharedProfiles(
        _ profiles: [PronunciationDictionaryProfile], modelKey: String, hiddenSize: Int?
    ) -> [PronunciationDictionaryProfile] {
        let eligible = profiles.filter {
            $0.isEligibleForMatching && (hiddenSize == nil || $0.hiddenSize == hiddenSize) &&
                ($0.modelKey == modelKey || ParakeetSpeechModelCatalog.sharesPronunciationFamily($0.modelKey, with: modelKey))
        }.sorted {
            let leftExact = $0.modelKey == modelKey, rightExact = $1.modelKey == modelKey
            if leftExact != rightExact { return leftExact }
            if $0.enrollments.count != $1.enrollments.count { return $0.enrollments.count > $1.enrollments.count }
            return $0.id < $1.id
        }
        var seen = Set<UUID>()
        return eligible.filter { seen.insert($0.dictionaryEntryID).inserted }
    }

    func enrollmentCount(
        dictionaryEntryID: UUID,
        modelKey: String
    ) -> Int {
        guard self.canAccess else { return 0 }
        self.loadIfNeeded()
        return self.document?.profiles.first {
            $0.dictionaryEntryID == dictionaryEntryID && $0.modelKey == modelKey
        }?.enrollments.count ?? 0
    }

    func upsert(
        dictionaryEntryID: UUID,
        label: String,
        modelKey: String,
        enrollments: [PronunciationEnrollmentCapture],
        automaticMatchingEnabled: Bool = false,
        expectedExistingEnrollments: [PronunciationEnrollmentCapture]? = nil,
        publication: (evidenceID: UUID, id: UUID?)? = nil,
        replacing sample: (entryID: UUID, evidenceID: UUID)? = nil,
        confirmPublication: (@MainActor @Sendable (_ replaced: Bool) async throws -> Void)? = nil,
        canPersist: @Sendable () -> Bool = { true }
    ) async throws {
        try self.requireAccess()
        guard canPersist() else { throw CancellationError() }
        guard let first = enrollments.first, !first.values.isEmpty else { return }
        guard PronunciationDictionaryProfile.hasConsistentFeatures(enrollments, modelKey: modelKey, hiddenSize: first.values.count) else {
            throw PronunciationDictionaryStoreError.inconsistentEnrollment
        }
        self.loadIfNeeded()
        var profiles = self.document?.profiles ?? []
        let replaced = sample.flatMap { Self.takeSample($0.evidenceID, entryID: $0.entryID, modelKey: modelKey, from: &profiles) }
        let existingIndex = profiles.firstIndex(where: {
            $0.dictionaryEntryID == dictionaryEntryID && $0.modelKey == modelKey
        })
        let existingEnrollments = existingIndex.map { profiles[$0].enrollments } ?? []
        if let expectedExistingEnrollments, existingEnrollments != expectedExistingEnrollments {
            throw PronunciationDictionaryStoreError.staleEvidence
        }
        var occurrences = Set(existingEnrollments.compactMap(Self.occurrenceKey))
        var prepared = enrollments.filter { capture in
            guard let key = Self.occurrenceKey(capture) else { return true }
            return occurrences.insert(key).inserted
        }
        guard !prepared.isEmpty else { return }
        var writtenInspectionIDs: [UUID] = []
        do {
            for index in prepared.indices {
                guard canPersist() else { throw CancellationError() }
                guard let evidence = prepared[index].pendingInspection else { continue }
                guard evidence.isValid, evidence.duration <= 15,
                      evidence.frames.allSatisfy({ $0.hiddenSize == first.values.count })
                else { throw PronunciationDictionaryStoreError.inconsistentEnrollment }
                let id = UUID()
                let url = self.inspectionURL(id)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .binary
                try encoder.encode(evidence).write(to: url, options: .atomic)
                writtenInspectionIDs.append(id)
                prepared[index].inspectionID = id
                prepared[index].pendingInspection = nil
            }
        } catch {
            for id in writtenInspectionIDs {
                try? FileManager.default.removeItem(at: self.inspectionURL(id))
            }
            throw error
        }
        var didPersist = false
        defer {
            if !didPersist {
                for id in writtenInspectionIDs {
                    try? FileManager.default.removeItem(at: self.inspectionURL(id))
                }
            }
        }
        let combinedEnrollments = existingEnrollments + prepared
        guard PronunciationDictionaryProfile.hasConsistentFeatures(combinedEnrollments, modelKey: modelKey, hiddenSize: first.values.count) else {
            throw PronunciationDictionaryStoreError.inconsistentEnrollment
        }
        let profile = PronunciationDictionaryProfile(
            dictionaryEntryID: dictionaryEntryID,
            label: label,
            modelKey: modelKey,
            hiddenSize: first.values.count,
            enrollments: Self.retainedEnrollments(combinedEnrollments),
            automaticMatchingEnabled: automaticMatchingEnabled || existingIndex.map { profiles[$0].automaticMatchingEnabled == true } == true,
            matchThreshold: existingIndex.flatMap { profiles[$0].matchThreshold }
        )
        let previous = existingIndex.map { profiles[$0] }
        if let index = existingIndex {
            profiles[index] = profile
        } else {
            profiles.append(profile)
        }
        let pending = try publication.map { publication in
            guard profile.enrollments.contains(where: { $0.originalAudioID == publication.evidenceID }) else {
                throw PronunciationDictionaryStoreError.staleEvidence
            }
            return PendingLearning(evidenceID: publication.evidenceID, publicationID: publication.id, previous: previous, replaced: replaced)
        }
        // The worker decides on the spelling while all new files are still private.
        // A rejected edit must never need to recreate a displaced file or a manifest.
        if let confirmPublication {
            try self.requireCurrentSnapshot()
            let destination = self.revision(for: dictionaryEntryID)
            let inode = self.loadedMetadataInode
            try await confirmPublication(replaced != nil)
            try Task.checkCancellation()
            try self.requireAccess()
            // Removing a word before its first sample changes its revision but leaves no profile to compare.
            guard destination == self.revision(for: dictionaryEntryID) else { throw PronunciationDictionaryStoreError.staleEvidence }
            if inode != self.loadedMetadataInode {
                // Undo may have saved a different word during the decision. Keep
                // that edit and reapply just our change, without repeating the
                // confirmation or the expensive audio extraction.
                guard var latest = self.document?.profiles,
                      latest.first(where: { $0.id == profile.id }) == previous else {
                    throw PronunciationDictionaryStoreError.staleEvidence
                }
                if let replaced {
                    guard latest.first(where: { $0.id == replaced.profile.id }) == replaced.profile,
                          let id = replaced.capture.originalAudioID else { throw PronunciationDictionaryStoreError.staleEvidence }
                    _ = Self.takeSample(id, entryID: replaced.profile.dictionaryEntryID, modelKey: modelKey, from: &latest)
                }
                guard let publication, !latest.contains(where: { row in
                    row.enrollments.contains { $0.originalAudioID == publication.evidenceID }
                }) else { throw PronunciationDictionaryStoreError.staleEvidence }
                if let index = latest.firstIndex(where: { $0.id == profile.id }) {
                    latest[index] = profile
                } else {
                    latest.append(profile)
                }
                profiles = latest
            }
        }
        try self.persist(Document(version: 1, profiles: profiles), pending: confirmPublication == nil ? pending : nil, canPersist: canPersist)
        didPersist = true
        if let replaced { self.revisions[replaced.profile.dictionaryEntryID] = UUID() }
        let retained = Set(profile.enrollments.compactMap(\.inspectionID))
        for id in writtenInspectionIDs where !retained.contains(id) {
            try? FileManager.default.removeItem(at: self.inspectionURL(id))
        }
    }

    private nonisolated static func takeSample(_ evidenceID: UUID, entryID: UUID, modelKey: String,
                                               from profiles: inout [PronunciationDictionaryProfile]) -> ReplacedSample? {
        guard let index = profiles.firstIndex(where: { $0.dictionaryEntryID == entryID && $0.modelKey == modelKey }),
              let captureIndex = profiles[index].enrollments.firstIndex(where: { $0.originalAudioID == evidenceID }) else { return nil }
        let profile = profiles[index]
        let capture = profiles[index].enrollments.remove(at: captureIndex)
        if profiles[index].enrollments.isEmpty { profiles.remove(at: index) }
        return ReplacedSample(profile: profile, profileIndex: index, capture: capture, captureIndex: captureIndex)
    }

    /// The user deleted the word or replaced the dictionary meanwhile. That sample must not return.
    private func forgetReplacedSample(entryID: UUID? = nil) {
        guard let replaced = self.pendingLearning?.replaced, entryID == nil || replaced.profile.dictionaryEntryID == entryID else { return }
        self.pendingLearning?.replaced = nil
        if let id = replaced.capture.audioFileID { self.pendingLearning?.files.removeValue(forKey: self.audioURL(id)) }
        if let id = replaced.capture.inspectionID { self.pendingLearning?.files.removeValue(forKey: self.inspectionURL(id)) }
    }

    /// Keep trained references when automatically learned examples reach the history limit.
    private nonisolated static func occurrenceKey(_ capture: PronunciationEnrollmentCapture) -> String? {
        guard let id = capture.sourceRecordingID, let range = capture.sourceFocalRange else { return nil }
        return "\(id):\(range.lowerBound):\(range.upperBound)"
    }

    static func retainedEnrollments(_ captures: [PronunciationEnrollmentCapture]) -> [PronunciationEnrollmentCapture] {
        var selected = Set(captures.indices.filter { captures[$0].isManualReference }.suffix(3))
        var seen = Set<String>(), distinct: [Int] = [], repeated: [Int] = []
        for index in captures.indices.reversed() where !selected.contains(index) {
            let observed = captures[index].observedText ?? ""
            let text = observed.count <= 80 ? observed : ""
            let latin = text.applyingTransform(.toLatin, reverse: false) ?? text
            let key = (latin.applyingTransform(.stripCombiningMarks, reverse: false) ?? latin)
                .lowercased().filter { $0.isLetter || $0.isNumber }
            if !captures[index].isManualReference, !key.isEmpty, seen.insert(key).inserted {
                distinct.append(index)
            } else { repeated.append(index) }
        }
        // A recording can contribute many occurrences but only one reference
        // to calibration. Older clips only have an audio ID.
        let ranked = distinct + repeated
        var recordings = Set<UUID>()
        for index in ranked {
            if selected.count == 3 { break }
            let capture = captures[index]
            guard let id = capture.sourceRecordingID ?? capture.originalAudioID,
                  capture.sourceRecordingID == nil || capture.observedText?.isEmpty == false,
                  recordings.insert(id).inserted else { continue }
            selected.insert(index)
        }
        // Fill remaining slots with the newest representative of each spelling,
        // then the newest repeats or legacy references.
        for index in ranked {
            if selected.count == 10 { break }
            selected.insert(index)
        }
        // Manual references first so the matcher can keep its existing calibration.
        return selected.sorted { lhs, rhs in
            let leftManual = captures[lhs].isManualReference
            let rightManual = captures[rhs].isManualReference
            return leftManual == rightManual ? lhs < rhs : leftManual
        }.map { captures[$0] }
    }

    static func matchingEnrollments(_ captures: [PronunciationEnrollmentCapture]) -> [PronunciationEnrollmentCapture] {
        let manual = Array(captures.filter(\.isManualReference).suffix(3))
        guard manual.count < 3 else { return manual }
        var recordings = Set<UUID>()
        var selected: [PronunciationEnrollmentCapture] = []
        // Keep every occurrence on disk, but count one vote per dictation.
        for item in captures.reversed() where !item.isManualReference {
            if let id = item.sourceRecordingID, !recordings.insert(id).inserted { continue }
            selected.append(item)
            if selected.count + manual.count == 3 { break }
        }
        return manual + selected.reversed()
    }

    /// Validated focal audio for legacy and new automatically learned references.
    func originalAudioSamples(for capture: PronunciationEnrollmentCapture, entryID: UUID) throws -> [Float] {
        try self.requireAccess()
        guard let id = capture.audioFileID,
              let file = try DictionaryCaptureEvidenceFile(url: self.audioURL(id), maximumBytes: 2_000_000, profile: self.profile)
        else { throw PronunciationDictionaryStoreError.inconsistentEnrollment }
        defer { file.close() }
        return try file.read { try Self.decodeOriginalAudio($0, capture: capture, entryID: entryID) }
    }

    private nonisolated static func decodeOriginalAudio(_ data: Data, capture: PronunciationEnrollmentCapture, entryID: UUID) throws -> [Float] {
        guard let id = capture.audioFileID else { throw PronunciationDictionaryStoreError.inconsistentEnrollment }
        let record = try JSONDecoder().decode(OriginalAudioRecord.self, from: data)
        guard record.version == 1, record.sampleRate == 16_000, record.encoding == "float32-little-endian",
              record.entryID == entryID, record.evidenceID == id, record.modelKey == capture.modelKey,
              record.pcmFloat32.count % MemoryLayout<Float>.size == 0,
              record.pcmFloat32.count <= 238_080 * MemoryLayout<Float>.size
        else {
            throw PronunciationDictionaryStoreError.inconsistentEnrollment
        }
        let samples = record.pcmFloat32.withUnsafeBytes { bytes in
            stride(from: 0, to: bytes.count, by: MemoryLayout<Float>.size).map { bytes.loadUnaligned(fromByteOffset: $0, as: Float.self) }
        }
        let range = record.focalSampleRange
        guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= samples.count,
              samples.allSatisfy(\.isFinite) else { throw PronunciationDictionaryStoreError.inconsistentEnrollment }
        return Array(samples[range])
    }

    /// Reads only the selected example. Legacy profiles explicitly have no evidence.
    func inspection(for id: UUID) throws -> DictionaryAudioInspection {
        try self.requireAccess()
        let url = self.inspectionURL(id)
        let attributes = try url.resourceValues(forKeys: [.fileSizeKey])
        guard let size = attributes.fileSize, size <= 24_000_000 else {
            throw PronunciationDictionaryStoreError.inconsistentEnrollment
        }
        let value = try PropertyListDecoder().decode(DictionaryAudioInspection.self, from: Data(contentsOf: url))
        guard value.isValid else { throw PronunciationDictionaryStoreError.inconsistentEnrollment }
        return value
    }

    /// UI playback uses the exact persisted enrollment and only its trained cut.
    /// A stale sheet cannot read an unrelated or replaced recording by UUID alone.
    func savedAudioSamples(for capture: PronunciationEnrollmentCapture, dictionaryEntryID: UUID, expectedProfileLabel: String) throws -> [Float] {
        try self.requireAccess()
        self.loadIfNeeded()
        guard let stored = self.document?.profiles.first(where: {
            $0.dictionaryEntryID == dictionaryEntryID && $0.modelKey == capture.modelKey && $0.label == expectedProfileLabel
        }), stored.enrollments.filter({ $0 == capture }).count == 1 else {
            throw PronunciationDictionaryStoreError.staleEvidence
        }
        if capture.originalAudioID != nil {
            return try self.originalAudioSamples(for: capture, entryID: dictionaryEntryID)
        }
        guard let id = capture.inspectionID else { throw PronunciationDictionaryStoreError.inconsistentEnrollment }
        let audio = try self.inspection(for: id)
        let lower = max(0, min(audio.recordedSampleCount, Int(audio.selectedStart * 16_000)))
        let upper = min(audio.recordedSampleCount, Int(audio.selectedEnd * 16_000))
        guard lower < upper else { throw PronunciationDictionaryStoreError.inconsistentEnrollment }
        return Array(audio.samples[lower..<upper])
    }

    /// Remove one exact enrollment, retaining its word, other models and examples.
    /// Persist owns orphan cleanup, so files shared by retained examples survive.
    func removeSavedSample(_ capture: PronunciationEnrollmentCapture, dictionaryEntryID: UUID, expectedProfileLabel: String) throws {
        try Task.checkCancellation()
        try self.requireAccess()
        self.loadIfNeeded()
        var profiles = self.document?.profiles ?? []
        guard let profileIndex = profiles.firstIndex(where: {
            $0.dictionaryEntryID == dictionaryEntryID && $0.modelKey == capture.modelKey && $0.label == expectedProfileLabel
        }) else { throw PronunciationDictionaryStoreError.staleEvidence }
        let matches = profiles[profileIndex].enrollments.indices.filter { profiles[profileIndex].enrollments[$0] == capture }
        guard matches.count == 1, let captureIndex = matches.first else { throw PronunciationDictionaryStoreError.staleEvidence }
        profiles[profileIndex].enrollments.remove(at: captureIndex)
        if profiles[profileIndex].enrollments.isEmpty { profiles.remove(at: profileIndex) }
        try Task.checkCancellation()
        try self.persist(Document(version: 1, profiles: profiles))
        self.revisions[dictionaryEntryID] = UUID()
    }

    private nonisolated func inspectionURL(_ id: UUID) -> URL {
        self.fileURL.deletingLastPathComponent().appendingPathComponent("pronunciation-inspection", isDirectory: true)
            .appendingPathComponent(id.uuidString).appendingPathExtension("plist")
    }

    /// Updates only this word's matching level; preserves recordings and text rules.
    func setMatchThreshold(_ threshold: Float, dictionaryEntryID: UUID) throws {
        try self.requireAccess()
        guard threshold.isFinite, (0.4...0.95).contains(threshold) else {
            throw PronunciationDictionaryStoreError.inconsistentEnrollment
        }
        self.loadIfNeeded()
        var profiles = self.document?.profiles ?? []
        guard profiles.contains(where: { $0.dictionaryEntryID == dictionaryEntryID }) else {
            throw PronunciationDictionaryStoreError.staleEvidence
        }
        for index in profiles.indices where profiles[index].dictionaryEntryID == dictionaryEntryID {
            profiles[index].matchThreshold = threshold
        }
        try self.persist(Document(version: 1, profiles: profiles))
    }

    func replaceAllProfiles(_ profiles: [PronunciationDictionaryProfile]) throws {
        try self.requireAccess()
        guard profiles.allSatisfy({ profile in
            PronunciationDictionaryProfile.hasConsistentFeatures(profile.enrollments, modelKey: profile.modelKey, hiddenSize: profile.hiddenSize)
        }) else {
            throw PronunciationDictionaryStoreError.inconsistentEnrollment
        }
        self.loadIfNeeded()
        try self.persist(Document(
            version: 1,
            profiles: profiles
        ))
        self.forgetReplacedSample()
        self.replacementGeneration = UUID()
    }

    func updateLabel(
        dictionaryEntryID: UUID,
        label: String
    ) throws {
        self.revisions[dictionaryEntryID] = UUID()
        self.loadIfNeeded()
        var profiles = self.document?.profiles ?? []
        var changed = false
        for index in profiles.indices where profiles[index].dictionaryEntryID == dictionaryEntryID {
            profiles[index].label = label
            changed = true
        }
        if changed {
            try self.persist(Document(
                version: 1,
                profiles: profiles
            ))
        }
        if self.pendingLearning?.replaced?.profile.dictionaryEntryID == dictionaryEntryID {
            self.pendingLearning?.replaced?.profile.label = label
        }
    }

    func delete(dictionaryEntryID: UUID) throws {
        try self.requireAccess()
        self.revisions[dictionaryEntryID] = UUID()
        self.loadIfNeeded()
        var profiles = self.document?.profiles ?? []
        profiles.removeAll { $0.dictionaryEntryID == dictionaryEntryID }
        try self.persist(Document(
            version: 1,
            profiles: profiles
        ))
        self.forgetReplacedSample(entryID: dictionaryEntryID)
    }

    struct Revision: Equatable {
        let entry: UUID
        let generation: UUID
    }

    func revision(for entryID: UUID) -> Revision {
        let revision = self.revisions[entryID] ?? UUID()
        self.revisions[entryID] = revision
        return Revision(
            entry: revision,
            generation: self.replacementGeneration
        )
    }

    /// Audio is written first; only the atomic profile write activates it for matching.
    /// An interrupted write can leave an inactive audio file, never a partial active enrollment.
    /// `replacing` names another word's sample of the same speech. That word loses it in the same write
    /// that activates the new one, so a failure leaves the old sample and its files as they were.
    @discardableResult
    func learnOriginalAudio(
        entryID: UUID,
        label: String,
        evidenceID: UUID,
        evidence: DictionaryLearningAudioEvidence,
        capture: PronunciationEnrollmentCapture,
        expectedRevision: Revision,
        publicationID: UUID? = nil,
        replacing sample: (entryID: UUID, evidenceID: UUID)? = nil,
        confirmPublication: (@MainActor @Sendable (_ replaced: Bool) async throws -> Void)? = nil,
        canPersist: @Sendable () -> Bool = { true }
    ) async throws -> Bool {
        try self.requireAccess()
        guard canPersist() else { throw CancellationError() }
        guard self.revision(for: entryID) == expectedRevision else {
            throw PronunciationDictionaryStoreError.staleEvidence
        }
        self.loadIfNeeded()
        try self.requireCurrentSnapshot()
        guard capture.modelKey == evidence.modelKey, !capture.values.isEmpty,
              capture.values.allSatisfy(\.isFinite), capture.sourceFrameCount > 0,
              !evidence.samples.isEmpty, evidence.samples.count <= 238_080,
              evidence.samples.allSatisfy(\.isFinite),
              evidence.focalSampleRange.lowerBound >= 0,
              evidence.focalSampleRange.upperBound <= evidence.samples.count,
              !evidence.focalSampleRange.isEmpty,
              evidence.sourceSampleRange.lowerBound >= 0,
              evidence.sourceSampleRange.upperBound <= DictionaryLearningRecording.maximumSamples,
              evidence.sourceSampleRange.count == evidence.samples.count
        else { throw PronunciationDictionaryStoreError.inconsistentEnrollment }
        let focalRange = (evidence.sourceSampleRange.lowerBound + evidence.focalSampleRange.lowerBound)..<(evidence.sourceSampleRange.lowerBound + evidence.focalSampleRange.upperBound)
        for profile in self.document?.profiles ?? [] {
            if profile.dictionaryEntryID == entryID, profile.label.caseInsensitiveCompare(label) != .orderedSame {
                throw PronunciationDictionaryStoreError.staleEvidence
            }
            for prior in profile.enrollments {
                if let sample, profile.dictionaryEntryID == sample.entryID, profile.modelKey == capture.modelKey,
                   prior.originalAudioID == sample.evidenceID { continue }
                let sameOccurrence = prior.sourceRecordingID == evidence.recordingID && prior.sourceFocalRange == focalRange
                if prior.originalAudioID == evidenceID {
                    guard profile.dictionaryEntryID == entryID, profile.modelKey == capture.modelKey, sameOccurrence else {
                        throw PronunciationDictionaryStoreError.inconsistentEnrollment
                    }
                    return false
                }
                if profile.dictionaryEntryID == entryID, profile.modelKey == capture.modelKey, sameOccurrence { return false }
            }
        }
        // A correction can keep its logical ID when moving between words.
        // Never overwrite a live file. One atomic profile write publishes the new
        // file and its metadata together, even to synchronous change observers.
        let occupied = try? self.audioURL(evidenceID).resourceValues(forKeys: [.isRegularFileKey])
        let fileID = sample?.evidenceID == evidenceID || occupied?.isRegularFile == true ? UUID() : evidenceID
        let record = OriginalAudioRecord(
            version: 1,
            sampleRate: 16_000,
            encoding: "float32-little-endian",
            entryID: entryID,
            intendedText: label,
            evidenceID: fileID,
            recordingID: evidence.recordingID,
            modelKey: evidence.modelKey,
            observedText: evidence.observedText,
            sourceSampleRange: evidence.sourceSampleRange,
            focalSampleRange: evidence.focalSampleRange,
            sourceWordRange: evidence.sourceWordRange,
            pcmFloat32: evidence.samples.withUnsafeBytes { Data($0) }
        )
        let url = self.audioURL(fileID)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try JSONEncoder().encode(record).write(to: url, options: .withoutOverwriting)
        var enrolled = capture
        enrolled.extractorVersion = capture.extractorVersion ?? "parakeet-encoder-mean-l2-v1"
        // History can reuse an approval ID after deletion. Date participates in
        // exact removal, but deliberately does not invalidate acoustic vetoes.
        enrolled.capturedAt = Date()
        enrolled.audioFileID = fileID
        enrolled.approvalID = fileID == evidenceID ? nil : evidenceID
        enrolled.observedText = evidence.observedText
        enrolled.sourceRecordingID = evidence.recordingID
        enrolled.sourceFocalRange = focalRange
        do {
            try await self.upsert(
                dictionaryEntryID: entryID,
                label: label,
                modelKey: capture.modelKey,
                enrollments: [enrolled],
                publication: (evidenceID, publicationID),
                replacing: sample,
                confirmPublication: confirmPublication,
                canPersist: canPersist
            )
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        return true
    }

    private var metadataInode: UInt64? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: self.fileURL.path)
        return (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value
    }

    // The metadata is always replaced atomically. An absent file is a valid
    // initial state, but unreadable or newer metadata must never become empty.
    private func requireCurrentSnapshot() throws {
        if self.metadataReadFailed {
            // A corrupt or newer document is not a stale training request. Changing
            // the revision here would keep the worker extracting the same audio.
            self.document = nil
            self.metadataReadFailed = false
            throw CocoaError(.fileReadCorruptFile)
        }
        let current = self.metadataInode
        guard current != self.loadedMetadataInode || (current == nil && FileManager.default.fileExists(atPath: self.fileURL.path)) else { return }
        var directory: ObjCBool = false
        if FileManager.default.fileExists(atPath: self.fileURL.path, isDirectory: &directory), directory.boolValue {
            throw CocoaError(.fileWriteUnknown)
        }
        // A failed save can be repaired by restoring the identical file at a
        // different inode. Keep the outstanding Undo only for an exact match.
        if let current, self.loadedMetadataInode != nil, let document = self.document,
           let data = try? Data(contentsOf: self.fileURL), data == (try? Self.encode(document)),
           self.metadataInode == current {
            self.loadedMetadataInode = current
            return
        }
        self.discardSnapshot()
        throw PronunciationDictionaryStoreError.staleEvidence
    }

    private func displacedFiles(audio: Set<UUID>, inspections: Set<UUID>, limit: Int = 1) throws -> [URL: Data] {
        guard audio.count <= limit, inspections.count <= limit else { throw PronunciationDictionaryStoreError.inconsistentEnrollment }
        var files: [URL: Data] = [:]
        func retain(_ url: URL, maximumBytes: Int) throws {
            guard let file = try DictionaryCaptureEvidenceFile(url: url, maximumBytes: maximumBytes, profile: self.profile) else { return }
            defer { file.close() }
            files[url] = try file.read { $0 }
        }
        for id in audio { try retain(self.audioURL(id), maximumBytes: 2_000_000) }
        for id in inspections { try retain(self.inspectionURL(id), maximumBytes: 24_000_000) }
        return files
    }

    /// Returns whether the accepted sample took the place of another word's sample.
    @discardableResult
    func commitOriginalAudio(evidenceID: UUID, publicationID: UUID) -> Bool {
        guard let pending = self.pendingLearning, pending.evidenceID == evidenceID, pending.publicationID == publicationID else { return false }
        self.pendingLearning = nil
        return pending.replaced != nil
    }

    /// Compensation can run in a cancelled worker. An old worker must never
    /// remove a newer enrollment, even if it reused the same evidence ID.
    func removeOriginalAudio(evidenceID: UUID, publicationID: UUID? = nil) throws {
        try self.requireAccess()
        guard let pending = self.pendingLearning, pending.evidenceID == evidenceID,
              pending.publicationID == publicationID else { return }
        guard let inode = pending.metadataInode, inode == self.metadataInode else {
            self.discardSnapshot()
            throw PronunciationDictionaryStoreError.staleEvidence
        }
        var profiles = self.document?.profiles ?? []
        guard let index = profiles.firstIndex(where: { $0.enrollments.contains { $0.originalAudioID == evidenceID } }) else { return }
        let entryID = profiles[index].dictionaryEntryID
        if let previous = pending.previous {
            profiles[index] = previous
        } else {
            profiles.remove(at: index)
        }
        if let replaced = pending.replaced {
            Self.restoreSample(replaced, to: &profiles)
        }
        var restored: [URL] = []
        do {
            for (url, data) in pending.files {
                try data.write(to: url, options: .withoutOverwriting)
                restored.append(url)
            }
            try self.persist(Document(version: 1, profiles: profiles))
            self.revisions[entryID] = UUID()
            if let replaced = pending.replaced { self.revisions[replaced.profile.dictionaryEntryID] = UUID() }
        } catch {
            for url in restored { try? FileManager.default.removeItem(at: url) }
            throw error
        }
    }

    private nonisolated static func restoreSample(_ replaced: ReplacedSample, to profiles: inout [PronunciationDictionaryProfile]) {
        if let index = profiles.firstIndex(where: { $0.id == replaced.profile.id }) {
            profiles[index].enrollments.insert(replaced.capture, at: min(replaced.captureIndex, profiles[index].enrollments.count))
        } else {
            var profile = replaced.profile
            profile.enrollments = [replaced.capture]
            profiles.insert(profile, at: min(replaced.profileIndex, profiles.count))
        }
    }

    private struct OriginalAudioRecord: Codable {
        let version: Int
        let sampleRate: Int
        let encoding: String
        let entryID: UUID
        let intendedText: String
        let evidenceID: UUID
        let recordingID: UUID
        let modelKey: String
        let observedText: String
        let sourceSampleRange: Range<Int>
        let focalSampleRange: Range<Int>
        let sourceWordRange: Range<Int>
        let pcmFloat32: Data
    }

    private nonisolated func audioURL(_ id: UUID) -> URL {
        self.fileURL.deletingLastPathComponent().appendingPathComponent(
            "pronunciation-audio",
            isDirectory: true
        )
        .appendingPathComponent(id.uuidString).appendingPathExtension("json")
    }

    private func loadIfNeeded() {
        guard self.canAccess else { return }
        guard self.document == nil else { return }
        let inode = self.metadataInode
        guard let data = try? Data(contentsOf: self.fileURL),
              let decoded = try? JSONDecoder().decode(
                  Document.self,
                  from: data
              ),
              decoded.version == 1
        else {
            self.metadataReadFailed = inode != nil || FileManager.default.fileExists(atPath: self.fileURL.path)
            self.document = Document(version: 1, profiles: [])
            return
        }
        self.loadedMetadataInode = inode
        self.document = decoded
        guard inode != nil, inode == self.metadataInode else { return }
        self.removeOrphanedAudio()
        self.removeOrphanedInspections()
    }

    /// A crash before the profile commit leaves an inactive clip; discard it after loading valid metadata.
    private func removeOrphanedAudio() {
        let referenced = Set((self.document?.profiles ?? []).flatMap(\.enrollments).compactMap(\.audioFileID))
        let directory = self.audioURL(UUID()).deletingLastPathComponent()
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        for file in files where file.pathExtension == "json" {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent), !referenced.contains(id) else { continue }
            // Another app process may be between its audio write and profile commit.
            guard let values = try? file.resourceValues(forKeys: [.contentModificationDateKey]),
                  let modified = values.contentModificationDate, modified.timeIntervalSinceNow < -60
            else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func removeOrphanedInspections() {
        let referenced = Set((self.document?.profiles ?? []).flatMap(\.enrollments).compactMap(\.inspectionID))
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: self.inspectionURL(UUID()).deletingLastPathComponent(), includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        for file in files where file.pathExtension == "plist" {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent), !referenced.contains(id),
                  let values = try? file.resourceValues(forKeys: [.contentModificationDateKey]),
                  let modified = values.contentModificationDate, modified.timeIntervalSinceNow < -60
            else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    private static func encode(_ document: Document) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(document)
    }

    private func persist(_ updated: Document, pending: PendingLearning? = nil, canPersist: @Sendable () -> Bool = { true }) throws {
        try self.requireAccess()
        let old = (self.document?.profiles ?? []).flatMap(\.enrollments)
        let new = updated.profiles.flatMap(\.enrollments)
        let removedAudio = Set(old.compactMap(\.audioFileID)).subtracting(new.compactMap(\.audioFileID))
        let removedInspections = Set(old.compactMap(\.inspectionID)).subtracting(new.compactMap(\.inspectionID))
        var learning = pending
        if learning != nil {
            // The replaced sample leaves together with one displaced by the history limit.
            learning?.files = try self.displacedFiles(audio: removedAudio, inspections: removedInspections, limit: pending?.replaced == nil ? 1 : 2)
        } else if let active = self.pendingLearning, let inode = active.metadataInode, inode == self.metadataInode,
                  let original = self.document?.profiles.first(where: { profile in
                      profile.enrollments.contains { $0.originalAudioID == active.evidenceID }
                  }), let current = updated.profiles.first(where: { $0.id == original.id }),
                  current.enrollments == original.enrollments {
            // A different word, a rename, or a threshold edit does not own
            // the pending sample. Carry metadata edits into the rollback.
            var previous = active.previous
            if current.label != original.label { previous?.label = current.label }
            if current.matchThreshold != original.matchThreshold { previous?.matchThreshold = current.matchThreshold }
            if current.automaticMatchingEnabled != original.automaticMatchingEnabled {
                previous?.automaticMatchingEnabled = current.automaticMatchingEnabled
            }
            learning = PendingLearning(evidenceID: active.evidenceID,
                publicationID: active.publicationID,
                previous: previous,
                replaced: active.replaced,
                files: active.files)
        }
        try FileManager.default.createDirectory(
            at: self.fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = try Self.encode(updated)
        guard canPersist() else { throw CancellationError() }
        try Self.publicationLock.withLock {
            try self.requireAccess()
            try self.requireCurrentSnapshot()
            try data.write(to: self.fileURL, options: .atomic)
            self.loadedMetadataInode = self.metadataInode
        }
        // Only unchanged enrollments may carry a pending token across writes.
        learning?.metadataInode = self.loadedMetadataInode
        self.pendingLearning = learning
        self.document = updated
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        for id in removedInspections {
            try? FileManager.default.removeItem(at: self.inspectionURL(id))
        }
        for id in removedAudio {
            try? FileManager.default.removeItem(at: self.audioURL(id))
        }
    }
}
