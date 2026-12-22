import CryptoKit
import Darwin
import Foundation

nonisolated enum PichiPublicationOutboxFailure: String, Error, Sendable {
    case invalidScope, invalidStorage, corruptRecord, capacityExceeded, unavailable
    case notAdmitted, invalidTransition, invalidSource, receiptConflict
}

nonisolated enum PichiPublicationDeliveryState: String, Codable, Sendable {
    case waitingForSource, queued, sending, retryScheduled, paused, acceptedCleanupPending, accepted, withheld, conflict, retired
}

nonisolated enum PichiPublicationPauseReason: String, CaseIterable, Codable, Sendable {
    case userRequested, profileTransition, uncertainDelivery, authenticationRequired
    case previousDelivery, accountReview, permissionReview, receiptReview, validationRejected, sourceConflict
    case retryBudgetExhausted, retryAfterBeyondBudget, transportUnavailable, storageUnavailable
}

/// Local metadata only. No root, process generation, credentials or mutable account
/// selection is serialized. The original POST assessment is deliberately always unbound.
nonisolated struct PichiPublicationOutboxRecord: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let sessionID: MeetingSessionID
    let owner: MeetingProfileOwnership
    let configuration: AccountPublicationConfiguration
    let operationID: UUID
    let sourceRevision: Int
    let automaticConsent: Bool
    var transcriptBytes: Data?
    var sourceSHA256: String?
    var localSourceSHA256: String?
    var attemptCount: Int
    var state: PichiPublicationDeliveryState
    var pauseReason: PichiPublicationPauseReason?
    var withholdingReason: PichiPublicationWithholdingReason?
    var nextAttemptAt: Date?
    var retryNotBefore: Date?
    var retryAfterRequiresReview: Bool?
    var receipt: PichiPublicationReceipt?
    var receiptPauseReason: PichiPublicationPauseReason?
    var legacySelection: LegacyPublicationSelection?
    var legacyBodySHA256: String?
    // Additive fields leave old explicit-send admissions unchanged.
    var automaticAccountContext: Bool?
    var mobileDraft: Bool?
    var requiresEncryptedPersistence: Bool?
    var deleteLocalAfterAcceptance: Bool?
    var canonicalSourceSHA256: String?
    var managerSpeakerHint: UUID?
    var sourcePurged: Bool?
    var serverRetryNotBefore: Date?

    var originalAssessment: PichiPublicationAssessment { .init(participantID: nil, criteriaIDs: []) }
    var multipartBoundary: String { "pichi-import-" + operationID.uuidString }
}

/// N2 supplies an immutable existing private root; N1 remains the only authority for
/// authorizing delivery. One runtime owner retains this actor for a given profile. The
/// filesystem lock also protects duplicate callbacks from separately opened store actors.
actor PichiPublicationOutboxStore {
    static let maximumPendingRecords = 32
    static let maximumPendingBytes = 24 * 1_024 * 1_024
    private static let maximumRecordBytes = 1_048_576
    private static let maximumAttemptCount = 10_000
    private let profile: PrivateProfileSnapshot
    private let configuration: AccountPublicationConfiguration
    private var cipher: MeetingRecordingCipher?
    private var recovered = false
    private var localRemovalScanAfter: String?

    init(profile: PrivateProfileSnapshot, destination: AccountPublicationConfiguration, cipher: MeetingRecordingCipher? = nil) {
        self.profile = profile
        self.configuration = destination
        self.cipher = cipher
    }

    init(profile: PrivateProfileSnapshot, configuration: AccountConfiguration) {
        self.init(profile: profile, destination: .oidc(configuration))
    }

    /// Header-only, confined discovery is available before loading a key. A lost key
    /// must never be replaced merely because encrypted records could not be decoded.
    nonisolated static func hasEncryptedPersistenceData(in profile: PrivateProfileSnapshot) throws -> Bool {
        let root = profile.rootDirectory
        guard root.isFileURL, root.path == root.standardizedFileURL.path,
              root.path == root.resolvingSymlinksInPath().path else { throw PichiPublicationOutboxFailure.invalidStorage }
        func validateDirectory(_ fd: Int32) throws {
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else { throw PichiPublicationOutboxFailure.invalidStorage }
        }
        func openChild(_ name: String, parent: Int32) throws -> Int32? {
            let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else {
                if errno == ENOENT { return nil }
                throw PichiPublicationOutboxFailure.invalidStorage
            }
            do { try validateDirectory(fd); return fd }
            catch { Darwin.close(fd); throw error }
        }
        let profileFD = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard profileFD >= 0 else {
            if errno == ENOENT { return false }
            throw PichiPublicationOutboxFailure.invalidStorage
        }
        defer { Darwin.close(profileFD) }
        try validateDirectory(profileFD)
        guard let cloud = try openChild("CloudPublication", parent: profileFD) else { return false }
        defer { Darwin.close(cloud) }
        guard let queue = try openChild("OutboxV1", parent: cloud) else { return false }
        defer { Darwin.close(queue) }
        var entries = 0
        for leaf in ["pending", "settled"] {
            guard let directory = try openChild(leaf, parent: queue) else { continue }
            defer { Darwin.close(directory) }
            let duplicate = dup(directory)
            guard duplicate >= 0, let stream = fdopendir(duplicate) else {
                if duplicate >= 0 { Darwin.close(duplicate) }
                throw PichiPublicationOutboxFailure.unavailable
            }
            defer { closedir(stream) }
            errno = 0
            while let entry = readdir(stream) {
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
                }
                if name == "." || name == ".." { continue }
                entries += 1
                guard entries <= 32_768, name.hasSuffix(".json"),
                      let id = UUID(uuidString: String(name.dropLast(5))), id.uuidString.lowercased() + ".json" == name else {
                    throw PichiPublicationOutboxFailure.invalidStorage
                }
                let file = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard file >= 0 else { throw PichiPublicationOutboxFailure.invalidStorage }
                defer { Darwin.close(file) }
                var info = stat()
                guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                      info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
                      info.st_size > 0, info.st_size <= maximumRecordBytes + MeetingRecordingCipher.envelopeOverhead else {
                    throw PichiPublicationOutboxFailure.invalidStorage
                }
                var header = Data(count: MeetingRecordingCipher.envelopePrefixBytes)
                let count = header.withUnsafeMutableBytes { Darwin.read(file, $0.baseAddress, $0.count) }
                guard count >= 0 else { throw PichiPublicationOutboxFailure.unavailable }
                header.count = count
                if MeetingRecordingCipher.isEncryptedEnvelope(header) { return true }
                // Every historical JSON record was emitted with sorted keys. Opaque or
                // damaged headers are not evidence that it is safe to replace a lost key.
                if header != Data("{\"attemp".utf8) { return true }
                errno = 0
            }
            guard errno == 0 else { throw PichiPublicationOutboxFailure.unavailable }
        }
        return false
    }

    func installCipher(_ candidate: MeetingRecordingCipher) throws {
        guard candidate.profileID == profile.id,
              cipher.map({ $0.hasSameKey(as: candidate) }) != false else { throw PichiPublicationOutboxFailure.invalidScope }
        cipher = candidate
    }

    func preflightAutomaticCapture() throws {
        guard cipher?.profileID == profile.id else { throw PichiPublicationOutboxFailure.unavailable }
        try withDirectories { directories in
            let records = try readPending(directories)
            guard records.count < Self.maximumPendingRecords,
                  records.reduce(0, { $0 + ($1.transcriptBytes?.count ?? 0) }) < Self.maximumPendingBytes else {
                throw PichiPublicationOutboxFailure.capacityExceeded
            }
        }
    }

    /// A durable false-consent marker prevents a repeated callback or later opt-in from
    /// converting this capture into historical publication. Capacity failures throw before
    /// admission; a later source cannot manufacture the missing capture record.
    func capture(id: MeetingSessionID, automaticConsent: Bool, automaticAccountContext: Bool = false, mobileDraft: Bool = false,
                 requiresEncryptedPersistence: Bool = false, deleteLocalAfterAcceptance: Bool = false) throws -> PichiPublicationOutboxRecord {
        try self.withDirectories { directories in
            if let existing = try self.lookup(id, directories) { return existing }
            if automaticConsent {
                let pending = try self.readPending(directories)
                guard pending.count < Self.maximumPendingRecords else { throw PichiPublicationOutboxFailure.capacityExceeded }
            }
            if requiresEncryptedPersistence, cipher?.profileID != profile.id { throw PichiPublicationOutboxFailure.unavailable }
            var record = PichiPublicationOutboxRecord(schemaVersion: 1, sessionID: id,
                owner: try self.owner(), configuration: self.configuration, operationID: UUID(),
                sourceRevision: 1, automaticConsent: automaticConsent, attemptCount: 0,
                state: automaticConsent ? .waitingForSource : .withheld)
            record.automaticAccountContext = automaticAccountContext ? true : nil
            record.mobileDraft = mobileDraft ? true : nil
            record.requiresEncryptedPersistence = requiresEncryptedPersistence ? true : nil
            record.deleteLocalAfterAcceptance = deleteLocalAfterAcceptance ? true : nil
            try self.commit(record, directories)
            return record
        }
    }

    /// Only an unprepared capture may be removed. Once exact source bytes exist they and
    /// their operation key survive cancellation, logout and response loss.
    func cancelCapture(id: MeetingSessionID) throws {
        try self.withDirectories { directories in
            guard let record = try self.lookup(id, directories), record.automaticConsent,
                  record.transcriptBytes == nil, record.attemptCount == 0,
                  [.waitingForSource, .paused].contains(record.state) else { return }
            guard unlinkat(directories.pending, self.name(id), 0) == 0,
                  fsync(directories.pending) == 0 else { throw PichiPublicationOutboxFailure.unavailable }
        }
    }

    func record(id: MeetingSessionID) throws -> PichiPublicationOutboxRecord? {
        try self.withDirectories { try self.lookup(id, $0) }
    }

    /// Keep the old immutable payload and operation ID without letting retired paid
    /// deliveries consume draft queue capacity or authorize removal of local audio.
    func retirePreviousDeliveriesForDrafts() throws {
        try withDirectories { directories in
            for var record in try readPending(directories) where record.mobileDraft != true {
                record.state = record.receipt == nil ? .retired : .accepted
                record.nextAttemptAt = nil
                record.retryNotBefore = nil
                record.serverRetryNotBefore = nil
                record.retryAfterRequiresReview = nil
                record.pauseReason = nil
                try commit(record, directories)
            }
        }
    }

    func pendingRecords() throws -> [PichiPublicationOutboxRecord] {
        try self.withDirectories { try self.readPending($0).sorted { $0.sessionID.uuidString < $1.sessionID.uuidString } }
    }

    /// A disabled current setting retains accepted sources without occupying the pending
    /// upload quota. The receipt stays authoritative and can never return to POST.
    func deferLocalRemovalWhileDisabled() throws {
        try withDirectories { directories in
            for var record in try readPending(directories) where record.state == .acceptedCleanupPending {
                record.state = .accepted
                try commit(record, directories)
            }
        }
    }

    /// Bounded batches revisit managed settled receipts when current retention consent
    /// changes. Only IDs are enumerated; at most 32 payloads are decoded per worker turn.
    func acceptedLocalRemovalCandidates() throws -> [PichiPublicationOutboxRecord] {
        try withDirectories { directories in
            let duplicate = dup(directories.settled)
            guard duplicate >= 0, let stream = fdopendir(duplicate) else {
                if duplicate >= 0 { Darwin.close(duplicate) }
                throw PichiPublicationOutboxFailure.unavailable
            }
            defer { closedir(stream) }
            rewinddir(stream)
            var names: [String] = []
            errno = 0
            while let entry = readdir(stream) {
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
                }
                if name == "." || name == ".." { continue }
                guard names.count < 32_768, name.hasSuffix(".json"),
                      let id = UUID(uuidString: String(name.dropLast(5))), self.name(id) == name else {
                    throw PichiPublicationOutboxFailure.corruptRecord
                }
                names.append(name); errno = 0
            }
            guard errno == 0 else { throw PichiPublicationOutboxFailure.unavailable }
            names.sort()
            let after = localRemovalScanAfter
            var selected = Array(names.lazy.filter { name in after.map { name > $0 } ?? true }.prefix(32))
            if selected.isEmpty { selected = Array(names.prefix(32)) }
            localRemovalScanAfter = selected.last == names.last ? nil : selected.last
            var records: [PichiPublicationOutboxRecord] = []
            for name in selected {
                try Task.checkCancellation()
                guard let id = UUID(uuidString: String(name.dropLast(5))),
                      let record = try read(id, directory: directories.settled) else {
                    throw PichiPublicationOutboxFailure.corruptRecord
                }
                if record.state == .accepted, record.automaticConsent,
                   record.receipt != nil, record.sourcePurged != true,
                   Self.validDigest(record.localSourceSHA256),
                   record.receiptPauseReason != .sourceConflict { records.append(record) }
            }
            return records
        }
    }

    /// The first eligible save wins even when later saved edits differ. No existing bytes,
    /// digest, boundary, destination or original assessment are ever replaced.
    func installSource(id: MeetingSessionID, source: PichiProtectedPublicationSource) throws -> PichiPublicationOutboxRecord {
        try self.withDirectories { directories in
            var record = try self.required(id, directories)
            guard record.automaticConsent else { throw PichiPublicationOutboxFailure.notAdmitted }
            if record.transcriptBytes != nil { return record }
            guard [.waitingForSource, .paused].contains(record.state), source.sessionID == id else {
                throw PichiPublicationOutboxFailure.invalidTransition
            }
            record.transcriptBytes = source.transcriptBytes
            record.sourceSHA256 = source.sourceSHA256
            record.localSourceSHA256 = source.localSourceSHA256
            record.canonicalSourceSHA256 = try PichiLegacyPublicationRequest.canonicalSourceSHA256(source.transcriptBytes)
            if record.mobileDraft == true {
                let body = try PichiLegacyPublicationRequest.draftBody(context: self.context(), transcriptBytes: source.transcriptBytes)
                record.legacyBodySHA256 = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
            } else if record.automaticAccountContext == true {
                record.managerSpeakerHint = try PichiLegacyPublicationRequest.confirmedLocalUserHint(in: source.transcriptBytes)
                let body = try PichiLegacyPublicationRequest.accountContextBody(context: self.context(),
                    transcriptBytes: source.transcriptBytes, managerSpeakerID: record.managerSpeakerHint)
                record.legacyBodySHA256 = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
            }
            if record.state == .waitingForSource { record.state = .queued }
            try self.validate(record, id: id)
            let pending = try self.readPending(directories)
            guard pending.reduce(0, { $0 + ($1.transcriptBytes?.count ?? 0) }) + source.transcriptBytes.count
                    <= Self.maximumPendingBytes else { throw PichiPublicationOutboxFailure.capacityExceeded }
            try self.commit(record, directories)
            return record
        }
    }

    func withhold(id: MeetingSessionID, reason: PichiPublicationWithholdingReason) throws -> PichiPublicationOutboxRecord {
        try self.withDirectories { directories in
            var record = try self.required(id, directories)
            if record.transcriptBytes != nil || record.state == .withheld { return record }
            record.state = .withheld; record.withholdingReason = reason; record.pauseReason = nil
            try self.commit(record, directories)
            return record
        }
    }

    /// Durable attempt advancement precedes I/O. Explicit retries keep the same immutable
    /// operation and monotonic count; after budget exhaustion only another explicit action
    /// can admit one further attempt.
    func beginAttempt(id: MeetingSessionID, now: Date = Date()) throws -> PichiPublicationOutboxRecord {
        try self.withDirectories { directories in
            var record = try self.required(id, directories)
            if case .legacy = record.configuration, record.legacySelection == nil,
               record.automaticAccountContext != true { throw PichiPublicationOutboxFailure.invalidTransition }
            guard now.timeIntervalSince1970.isFinite, record.transcriptBytes != nil,
                  record.state == .queued || (record.state == .retryScheduled && (record.nextAttemptAt ?? .distantFuture) <= now),
                  record.retryAfterRequiresReview != true, (record.retryNotBefore ?? .distantPast) <= now,
                  record.attemptCount < Self.maximumAttemptCount else { throw PichiPublicationOutboxFailure.invalidTransition }
            record.attemptCount += 1; record.state = .sending; record.nextAttemptAt = nil; record.retryNotBefore = nil; record.pauseReason = nil
            record.serverRetryNotBefore = nil
            try self.commit(record, directories)
            return record
        }
    }

    /// The first explicit legacy choice wins. The exact body is deterministic from the
    /// already-frozen source and this binding, and its durable digest proves every replay.
    func freezeLegacySelection(id: MeetingSessionID, selection: LegacyPublicationSelection) throws -> PichiPublicationOutboxRecord {
        try self.withDirectories { directories in
            var record = try self.required(id, directories)
            guard case .legacy = record.configuration, record.automaticAccountContext != true,
                  let bytes = record.transcriptBytes else {
                throw PichiPublicationOutboxFailure.invalidSource
            }
            if let existing = record.legacySelection {
                guard existing == selection else { throw PichiPublicationOutboxFailure.receiptConflict }
                return record
            }
            guard record.attemptCount == 0, record.receipt == nil else { throw PichiPublicationOutboxFailure.invalidTransition }
            let body = try PichiLegacyPublicationRequest.importBody(context: self.context(), transcriptBytes: bytes, selection: selection)
            record.legacySelection = selection
            record.legacyBodySHA256 = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
            try self.commit(record, directories)
            return record
        }
    }

    /// Receipt acceptance is committed to settled storage before removing pending state.
    /// A crash between these writes leaves a verified settled record authoritative.
    func accept(id: MeetingSessionID, receipt: PichiPublicationReceipt, queueLocalRemoval: Bool = true) throws -> PichiPublicationOutboxRecord {
        try self.withDirectories { directories in
            var record = try self.required(id, directories)
            guard record.transcriptBytes != nil, record.state != .withheld, record.state != .conflict else {
                throw PichiPublicationOutboxFailure.invalidTransition
            }
            try self.checkReceipt(receipt, replacing: record.receipt)
            record.receipt = receipt
            record.state = queueLocalRemoval && record.automaticAccountContext == true && record.deleteLocalAfterAcceptance == true
                ? .acceptedCleanupPending : .accepted
            record.pauseReason = nil; record.nextAttemptAt = nil; record.retryNotBefore = nil
            try self.commit(record, directories)
            return record
        }
    }

    /// Status and effective PATCH replies update only current analysis state, retaining
    /// the original POST fingerprint and exact import/recording IDs.
    func updateReceipt(id: MeetingSessionID, receipt: PichiPublicationReceipt) throws -> PichiPublicationOutboxRecord {
        try self.withDirectories { directories in
            var record = try self.required(id, directories)
            guard [.accepted, .acceptedCleanupPending].contains(record.state), record.receipt != nil else { throw PichiPublicationOutboxFailure.invalidTransition }
            try self.checkReceipt(receipt, replacing: record.receipt)
            record.receipt = receipt
            record.receiptPauseReason = nil; record.retryNotBefore = nil; record.retryAfterRequiresReview = nil
            try self.commit(record, directories)
            return record
        }
    }

    /// Called only after the existing coordinator has removed its owned local source.
    /// The settled tombstone retains idempotency/status binding, never transcript content.
    func completeLocalRemoval(id: MeetingSessionID, currentPolicyAllowsRemoval: Bool = false) throws -> PichiPublicationOutboxRecord {
        try withDirectories { directories in
            var record = try required(id, directories)
            if record.state == .accepted, record.sourcePurged == true { return record }
            guard [.accepted, .acceptedCleanupPending].contains(record.state), record.receipt != nil,
                  record.automaticConsent, Self.validDigest(record.localSourceSHA256),
                  currentPolicyAllowsRemoval || record.deleteLocalAfterAcceptance == true else {
                throw PichiPublicationOutboxFailure.invalidTransition
            }
            record.deleteLocalAfterAcceptance = true
            record.transcriptBytes = nil; record.sourcePurged = true; record.state = .accepted
            try commit(record, directories)
            return record
        }
    }

    /// A failed GET/PATCH never reopens POST delivery or erases accepted cloud history.
    /// Keep its safe review state durable alongside the immutable receipt and source.
    func pauseReceipt(id: MeetingSessionID, reason: PichiPublicationPauseReason,
                      retryAfter: PichiPublicationRetryAfter? = nil, now: Date = Date()) throws -> PichiPublicationOutboxRecord {
        try self.withDirectories { directories in
            var record = try self.required(id, directories)
            guard [.accepted, .acceptedCleanupPending].contains(record.state), record.receipt != nil, now.timeIntervalSince1970.isFinite else {
                throw PichiPublicationOutboxFailure.invalidTransition
            }
            record.receiptPauseReason = reason
            switch retryAfter {
            case let .seconds(delay):
                let deadline = now.addingTimeInterval(delay)
                if delay.isFinite, delay >= 0, deadline.timeIntervalSince1970.isFinite, deadline <= .distantFuture {
                    record.retryNotBefore = max(record.retryNotBefore ?? deadline, deadline)
                } else { record.retryAfterRequiresReview = true }
            case .beyondAutomaticWindow: record.retryAfterRequiresReview = true
            case nil: break
            }
            try self.commit(record, directories)
            return record
        }
    }

    func scheduleRetry(id: MeetingSessionID, decision: PichiPublicationRetryDecision,
                       retryAfter: PichiPublicationRetryAfter? = nil,
                       now: Date = Date()) throws -> PichiPublicationOutboxRecord {
        try self.withDirectories { directories in
            var record = try self.required(id, directories)
            guard record.state == .sending, now.timeIntervalSince1970.isFinite else {
                throw PichiPublicationOutboxFailure.invalidTransition
            }
            switch retryAfter {
            case let .seconds(delay):
                let deadline = now.addingTimeInterval(delay)
                if delay.isFinite, delay >= 0, deadline.timeIntervalSince1970.isFinite, deadline <= .distantFuture {
                    record.retryNotBefore = deadline
                    if record.automaticAccountContext == true { record.serverRetryNotBefore = deadline }
                } else { record.retryAfterRequiresReview = true }
            case .beyondAutomaticWindow: record.retryAfterRequiresReview = true
            case nil: break
            }
            let proposed = record.automaticAccountContext == true
                ? PichiPublicationRetryPolicy.automaticContextDecision(afterAttempt: record.attemptCount, retryAfter: retryAfter)
                : retryAfter.map { PichiPublicationRetryPolicy.decision(afterAttempt: record.attemptCount, retryAfter: $0) } ?? decision
            let bounded: PichiPublicationRetryDecision
            switch proposed {
            case let .retry(afterSeconds: delay):
                bounded = record.automaticAccountContext == true
                    ? PichiPublicationRetryPolicy.automaticContextDecision(afterAttempt: record.attemptCount, retryAfter: .seconds(delay))
                    : PichiPublicationRetryPolicy.decision(afterAttempt: record.attemptCount, retryAfter: .seconds(delay))
            case .pause: bounded = proposed
            }
            switch record.retryAfterRequiresReview == true ? .pause(.retryAfterBeyondBudget) : bounded {
            case let .retry(afterSeconds: delay):
                record.state = .retryScheduled; record.nextAttemptAt = now.addingTimeInterval(delay); record.retryNotBefore = record.nextAttemptAt
            case let .pause(reason):
                record.state = .paused; record.nextAttemptAt = nil
                record.pauseReason = reason == .retryBudgetExhausted ? .retryBudgetExhausted : .retryAfterBeyondBudget
            }
            try self.commit(record, directories)
            return record
        }
    }

    func pause(id: MeetingSessionID, reason: PichiPublicationPauseReason) throws -> PichiPublicationOutboxRecord {
        try self.withDirectories { directories in
            var record = try self.required(id, directories)
            if [.accepted, .acceptedCleanupPending, .withheld, .conflict].contains(record.state) { return record }
            record.retryNotBefore = record.nextAttemptAt ?? record.retryNotBefore
            record.state = reason == .sourceConflict ? .conflict : .paused
            record.pauseReason = reason; record.nextAttemptAt = nil
            try self.commit(record, directories)
            return record
        }
    }

    func pauseAll(reason: PichiPublicationPauseReason = .profileTransition) throws {
        try self.withDirectories { directories in
            for var record in try self.readPending(directories) {
                if record.state == .acceptedCleanupPending { continue }
                // A profile transition must not turn billing/permission/validation review
                // or an exhausted retry budget into automatically resumable delivery.
                if record.state == .paused, let pause = record.pauseReason,
                   ![.profileTransition, .userRequested, .uncertainDelivery].contains(pause) { continue }
                record.retryNotBefore = record.nextAttemptAt ?? record.retryNotBefore
                record.state = reason == .sourceConflict ? .conflict : .paused
                record.pauseReason = reason; record.nextAttemptAt = nil
                try self.commit(record, directories)
            }
        }
    }

    func explicitRetry(id: MeetingSessionID, now: Date = Date()) throws -> PichiPublicationOutboxRecord {
        try self.withDirectories { directories in
            var record = try self.required(id, directories)
            guard Self.explicitRetryGate(record).admits(now: now) else { throw PichiPublicationOutboxFailure.invalidTransition }
            if record.transcriptBytes == nil { record.state = .waitingForSource; record.nextAttemptAt = nil }
            else if let due = record.retryNotBefore, due > now { record.state = .retryScheduled; record.nextAttemptAt = due }
            else { record.state = .queued; record.nextAttemptAt = nil }
            record.pauseReason = nil
            try self.commit(record, directories)
            return record
        }
    }

    /// The one answer to "is an explicit retry admitted for this record at this time". A server
    /// deadline binds until it is within the automatic window, or until it passes once the
    /// automatic attempt budget of an ordinary record is spent.
    nonisolated static func explicitRetryGate(_ record: PichiPublicationOutboxRecord) -> PichiPublicationExplicitRetryGate {
        guard record.automaticConsent, [.paused, .retryScheduled, .queued].contains(record.state),
              record.retryAfterRequiresReview != true, record.attemptCount < Self.maximumAttemptCount,
              record.transcriptBytes != nil || record.attemptCount == 0 else { return .never }
        guard let due = record.retryNotBefore else { return .open }
        let budgetSpent = record.automaticAccountContext != true
            && record.attemptCount >= PichiPublicationRetryPolicy.maximumAutomaticAttempts
        return .init(opensAt: budgetSpent ? due : due.addingTimeInterval(-PichiPublicationRetryPolicy.maximumAutomaticDelay))
    }

    private struct Directories { let root: Int32; let pending: Int32; let settled: Int32 }

    /// Skip only our own offline backoff on a genuine availability/foreground wake.
    /// HTTP Retry-After remains authoritative across every wake and restart.
    func expediteAutomaticNetworkRetries(now: Date = Date()) throws {
        try withDirectories { directories in
            for var record in try readPending(directories) where record.automaticAccountContext == true && record.state == .retryScheduled {
                guard record.retryAfterRequiresReview != true,
                      (record.serverRetryNotBefore ?? .distantPast) <= now else { continue }
                record.state = .queued; record.nextAttemptAt = nil; record.retryNotBefore = nil
                try commit(record, directories)
            }
        }
    }

    private func owner() throws -> MeetingProfileOwnership {
        do { try configuration.validate() } catch { throw PichiPublicationOutboxFailure.invalidScope }
        guard !profile.isGuest, let context = profile.context,
              configuration.matches(context.identity),
              let organization = context.organizationID, let workspace = context.workspaceID,
              ([profile.id, organization, workspace] + context.identity.storageComponents).allSatisfy(Self.validID)
        else { throw PichiPublicationOutboxFailure.invalidScope }
        return .init(profile: profile)
    }

    private static func validID(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.utf8.count <= 512
            && value.rangeOfCharacter(from: .controlCharacters) == nil
    }

    private func context() throws -> AccountContext {
        guard let context = profile.context else { throw PichiPublicationOutboxFailure.invalidScope }
        return context
    }

    private func validate(_ record: PichiPublicationOutboxRecord, id: UUID) throws {
        guard record.schemaVersion == 1, record.sourceRevision == 1, record.sessionID == id,
              record.owner == (try self.owner()), record.configuration == self.configuration,
              (0...Self.maximumAttemptCount).contains(record.attemptCount),
              record.nextAttemptAt?.timeIntervalSince1970.isFinite != false,
              record.retryNotBefore?.timeIntervalSince1970.isFinite != false,
              record.serverRetryNotBefore?.timeIntervalSince1970.isFinite != false else {
            throw PichiPublicationOutboxFailure.corruptRecord
        }
        if let localDigest = record.localSourceSHA256, !Self.validDigest(localDigest) { throw PichiPublicationOutboxFailure.corruptRecord }
        if let canonical = record.canonicalSourceSHA256, !Self.validDigest(canonical) { throw PichiPublicationOutboxFailure.corruptRecord }
        let automatic = record.automaticAccountContext == true
        if record.mobileDraft == true, !automatic || record.managerSpeakerHint != nil { throw PichiPublicationOutboxFailure.corruptRecord }
        if let receipt = record.receipt, (record.mobileDraft == true) != (receipt.analysisState == .draft) { throw PichiPublicationOutboxFailure.corruptRecord }
        let hasAcceptanceBinding = record.mobileDraft == true ? record.receipt?.analysisState == .draft : record.receipt?.accountContextPolicyCriteriaIDs != nil
        if automatic, record.transcriptBytes != nil, !Self.validDigest(record.localSourceSHA256) { throw PichiPublicationOutboxFailure.corruptRecord }
        let purged = record.sourcePurged == true
        if automatic {
            guard case .legacy = configuration, record.automaticConsent,
                  record.requiresEncryptedPersistence == true, record.legacySelection == nil else {
                throw PichiPublicationOutboxFailure.corruptRecord
            }
        }
        if purged {
            guard record.automaticConsent, record.deleteLocalAfterAcceptance == true, record.state == .accepted,
                  record.transcriptBytes == nil, record.receipt != nil,
                  Self.validDigest(record.sourceSHA256), Self.validDigest(record.localSourceSHA256) else {
                throw PichiPublicationOutboxFailure.corruptRecord
            }
            switch configuration {
            case .oidc:
                guard !automatic, record.legacySelection == nil, record.legacyBodySHA256 == nil else {
                    throw PichiPublicationOutboxFailure.corruptRecord
                }
            case .legacy:
                guard Self.validDigest(record.legacyBodySHA256),
                      (automatic ? hasAcceptanceBinding && Self.validDigest(record.canonicalSourceSHA256)
                        : record.legacySelection != nil) else {
                    throw PichiPublicationOutboxFailure.corruptRecord
                }
            }
        } else if (record.transcriptBytes == nil) != (record.sourceSHA256 == nil) {
            throw PichiPublicationOutboxFailure.corruptRecord
        }
        if let bytes = record.transcriptBytes, let digest = record.sourceSHA256 {
            do {
                guard SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == digest else {
                    throw PichiPublicationOutboxFailure.corruptRecord
                }
                if let canonical = record.canonicalSourceSHA256 {
                    guard try PichiLegacyPublicationRequest.canonicalSourceSHA256(bytes) == canonical else {
                        throw PichiPublicationOutboxFailure.corruptRecord
                    }
                } else if automatic { throw PichiPublicationOutboxFailure.corruptRecord }
                switch configuration {
                case .oidc(let oidc):
                    guard !automatic, record.legacySelection == nil, record.legacyBodySHA256 == nil else { throw PichiPublicationOutboxFailure.corruptRecord }
                    _ = try PichiPublicationRequest.importSource(configuration: oidc, context: self.context(),
                        operationID: record.operationID, transcriptBytes: bytes, sourceSHA256: digest,
                        assessment: record.originalAssessment, boundary: record.multipartBoundary)
                case .legacy:
                    _ = try PichiProtectedPublicationPayload.validate(bytes)
                    if automatic {
                        let body = try record.mobileDraft == true
                            ? PichiLegacyPublicationRequest.draftBody(context: self.context(), transcriptBytes: bytes)
                            : PichiLegacyPublicationRequest.accountContextBody(context: self.context(), transcriptBytes: bytes, managerSpeakerID: record.managerSpeakerHint)
                        guard record.legacyBodySHA256 == SHA256.hash(data: body).map({ String(format: "%02x", $0) }).joined() else {
                            throw PichiPublicationOutboxFailure.corruptRecord
                        }
                    } else if let selection = record.legacySelection {
                        let body = try PichiLegacyPublicationRequest.importBody(context: self.context(), transcriptBytes: bytes, selection: selection)
                        guard record.legacyBodySHA256 == SHA256.hash(data: body).map({ String(format: "%02x", $0) }).joined() else {
                            throw PichiPublicationOutboxFailure.corruptRecord
                        }
                    } else if record.legacyBodySHA256 != nil || record.attemptCount > 0 { throw PichiPublicationOutboxFailure.corruptRecord }
                }
                guard let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                      let sourceID = object["sessionID"] as? String, UUID(uuidString: sourceID) == id else {
                    throw PichiPublicationOutboxFailure.corruptRecord
                }
            } catch is CancellationError { throw CancellationError() }
            catch { throw PichiPublicationOutboxFailure.corruptRecord }
        }
        let hasSource = record.transcriptBytes != nil
        let validState: Bool
        switch record.state {
        case .retired:
            validState = !purged && record.mobileDraft != true && record.receipt == nil && record.pauseReason == nil
        case .waitingForSource:
            validState = record.automaticConsent && !hasSource && record.attemptCount == 0 && record.pauseReason == nil
        case .queued:
            validState = record.automaticConsent && hasSource && record.pauseReason == nil
        case .sending:
            validState = record.automaticConsent && hasSource && record.attemptCount > 0 && record.pauseReason == nil
        case .retryScheduled:
            validState = record.automaticConsent && hasSource && record.attemptCount > 0
                && (automatic || record.attemptCount < PichiPublicationRetryPolicy.maximumAutomaticAttempts)
                && record.nextAttemptAt != nil && record.pauseReason == nil
        case .paused:
            validState = record.automaticConsent && record.pauseReason != nil
                && (record.pauseReason != .uncertainDelivery || record.attemptCount > 0)
                && (record.pauseReason != .retryBudgetExhausted || record.attemptCount >= PichiPublicationRetryPolicy.maximumAutomaticAttempts)
        case .acceptedCleanupPending:
            validState = automatic && record.deleteLocalAfterAcceptance == true && hasSource
                && hasAcceptanceBinding && record.pauseReason == nil
        case .accepted:
            validState = record.automaticConsent && (hasSource || purged) && record.receipt != nil && record.pauseReason == nil
        case .withheld:
            validState = !hasSource && record.attemptCount == 0 && (record.withholdingReason != nil || !record.automaticConsent) && record.pauseReason == nil
        case .conflict:
            validState = record.automaticConsent && hasSource && record.pauseReason == .sourceConflict
        }
        let accepted = record.state == .accepted || record.state == .acceptedCleanupPending
        guard validState, record.attemptCount == 0 || hasSource || purged,
              accepted == (record.receipt != nil), accepted || record.receiptPauseReason == nil,
              (record.state == .retryScheduled) == (record.nextAttemptAt != nil),
              record.state == .withheld || record.withholdingReason == nil else {
            throw PichiPublicationOutboxFailure.corruptRecord
        }
        if let receipt = record.receipt {
            do { try self.checkReceipt(receipt, replacing: nil) }
            catch { throw PichiPublicationOutboxFailure.corruptRecord }
        }
    }

    private static func validDigest(_ value: String?) -> Bool {
        value?.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil
    }

    private func checkReceipt(_ receipt: PichiPublicationReceipt, replacing old: PichiPublicationReceipt?) throws {
        guard receipt.schemaVersion == 1, Self.validID(receipt.importID), Self.validID(receipt.recordingID),
              old.map({ $0.importID == receipt.importID && $0.recordingID == receipt.recordingID
                  && $0.accountContextPolicyCriteriaIDs == receipt.accountContextPolicyCriteriaIDs }) != false else {
            throw PichiPublicationOutboxFailure.receiptConflict
        }
    }

    private func withDirectories<T>(_ operation: (Directories) throws -> T) throws -> T {
        try Task.checkCancellation()
        _ = try self.owner()
        let url = profile.rootDirectory
        guard url.isFileURL, url.path == url.standardizedFileURL.path,
              url.path == url.resolvingSymlinksInPath().path else { throw PichiPublicationOutboxFailure.invalidStorage }
        let profileFD = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard profileFD >= 0 else { throw PichiPublicationOutboxFailure.invalidStorage }
        defer { Darwin.close(profileFD) }
        try self.checkDirectory(profileFD)
        let cloud = try self.openSubdirectory("CloudPublication", parent: profileFD)
        defer { Darwin.close(cloud) }
        let root = try self.openSubdirectory("OutboxV1", parent: cloud)
        defer { Darwin.close(root) }
        let lock = openat(root, ".lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw PichiPublicationOutboxFailure.invalidStorage }
        defer { Darwin.close(lock) }
        var info = stat()
        guard fstat(lock, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else { throw PichiPublicationOutboxFailure.invalidStorage }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw PichiPublicationOutboxFailure.unavailable }
        defer { flock(lock, LOCK_UN) }
        try self.removeOrphanedWrites(root: root)
        let pending = try self.openSubdirectory("pending", parent: root)
        defer { Darwin.close(pending) }
        let settled = try self.openSubdirectory("settled", parent: root)
        defer { Darwin.close(settled) }
        let directories = Directories(root: root, pending: pending, settled: settled)
        if !recovered {
            for var record in try self.readPending(directories) where record.state == .sending {
                record.state = .paused; record.pauseReason = .uncertainDelivery
                try self.commit(record, directories)
            }
            recovered = true
        }
        return try operation(directories)
    }

    /// A process crash can bypass commit's defer after writing a private transaction
    /// copy. No admission or HTTP can depend on that copy until its rename commits.
    /// Under this same exclusive lock it is safe to remove only validated store temps.
    private func removeOrphanedWrites(root: Int32) throws {
        let duplicate = dup(root)
        guard duplicate >= 0, let stream = fdopendir(duplicate) else {
            if duplicate >= 0 { Darwin.close(duplicate) }
            throw PichiPublicationOutboxFailure.unavailable
        }
        defer { closedir(stream) }
        rewinddir(stream)
        var scanned = 0, removed = false, totalBytes: Int64 = 0
        let legacyPrefix = Data("{\"attemp".utf8), cipherPrefix = Data("MRCE0001".utf8)
        errno = 0
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            scanned += 1
            guard scanned <= 1_024 else { throw PichiPublicationOutboxFailure.invalidStorage }
            guard name.hasPrefix(".write-") else { continue }
            guard name.hasSuffix(".tmp"),
                  UUID(uuidString: String(name.dropFirst(7).dropLast(4))) != nil else {
                throw PichiPublicationOutboxFailure.invalidStorage
            }
            let file = openat(root, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard file >= 0 else { throw PichiPublicationOutboxFailure.invalidStorage }
            defer { Darwin.close(file) }
            var info = stat()
            guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  info.st_uid == geteuid(), info.st_mode & 0o077 == 0, info.st_size >= 0,
                  info.st_size <= Self.maximumRecordBytes + MeetingRecordingCipher.envelopeOverhead else {
                throw PichiPublicationOutboxFailure.invalidStorage
            }
            totalBytes += info.st_size
            guard totalBytes <= Int64(Self.maximumPendingBytes + Self.maximumRecordBytes) else {
                throw PichiPublicationOutboxFailure.invalidStorage
            }
            var header = Data(count: min(MeetingRecordingCipher.envelopePrefixBytes, Int(info.st_size)))
            let count = header.withUnsafeMutableBytes { Darwin.read(file, $0.baseAddress, $0.count) }
            guard count == header.count,
                  cipherPrefix.starts(with: header) || legacyPrefix.starts(with: header) else {
                throw PichiPublicationOutboxFailure.invalidStorage
            }
            guard unlinkat(root, name, 0) == 0 else { throw PichiPublicationOutboxFailure.unavailable }
            removed = true; errno = 0
        }
        guard errno == 0 else { throw PichiPublicationOutboxFailure.unavailable }
        if removed, fsync(root) != 0 { throw PichiPublicationOutboxFailure.unavailable }
    }

    private func checkDirectory(_ fd: Int32) throws {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else { throw PichiPublicationOutboxFailure.invalidStorage }
    }

    private func openSubdirectory(_ name: String, parent: Int32) throws -> Int32 {
        if mkdirat(parent, name, 0o700) == 0 {
            guard fsync(parent) == 0 else { throw PichiPublicationOutboxFailure.unavailable }
        } else if errno != EEXIST { throw PichiPublicationOutboxFailure.unavailable }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw PichiPublicationOutboxFailure.invalidStorage }
        do { try self.checkDirectory(fd); return fd }
        catch { Darwin.close(fd); throw error }
    }

    private func name(_ id: UUID) -> String { id.uuidString.lowercased() + ".json" }

    private func required(_ id: UUID, _ directories: Directories) throws -> PichiPublicationOutboxRecord {
        guard let record = try self.lookup(id, directories) else { throw PichiPublicationOutboxFailure.notAdmitted }
        return record
    }

    private func lookup(_ id: UUID, _ directories: Directories) throws -> PichiPublicationOutboxRecord? {
        if let settled = try self.read(id, directory: directories.settled) {
            guard [.accepted, .withheld, .conflict, .retired].contains(settled.state) else { throw PichiPublicationOutboxFailure.corruptRecord }
            // Validate any interrupted pending copy too; preserve either copy on damage.
            if let pending = try self.read(id, directory: directories.pending) {
                guard self.sameSource(pending, settled) else { throw PichiPublicationOutboxFailure.corruptRecord }
            }
            return settled
        }
        return try self.read(id, directory: directories.pending)
    }

    private func sameSource(_ lhs: PichiPublicationOutboxRecord, _ rhs: PichiPublicationOutboxRecord) -> Bool {
        let sameContent = lhs.transcriptBytes == rhs.transcriptBytes
            || (rhs.sourcePurged == true && lhs.sourceSHA256 == rhs.sourceSHA256
                && lhs.canonicalSourceSHA256 == rhs.canonicalSourceSHA256)
        return lhs.sessionID == rhs.sessionID && lhs.operationID == rhs.operationID && lhs.owner == rhs.owner
            && lhs.configuration == rhs.configuration && lhs.automaticConsent == rhs.automaticConsent
            && sameContent && lhs.sourceSHA256 == rhs.sourceSHA256 && lhs.localSourceSHA256 == rhs.localSourceSHA256
            && lhs.canonicalSourceSHA256 == rhs.canonicalSourceSHA256
            && lhs.legacySelection == rhs.legacySelection && lhs.legacyBodySHA256 == rhs.legacyBodySHA256
            && lhs.automaticAccountContext == rhs.automaticAccountContext
            && lhs.mobileDraft == rhs.mobileDraft
            && lhs.requiresEncryptedPersistence == rhs.requiresEncryptedPersistence
            && (lhs.deleteLocalAfterAcceptance == rhs.deleteLocalAfterAcceptance || rhs.sourcePurged == true)
            && lhs.managerSpeakerHint == rhs.managerSpeakerHint
    }

    private func readPending(_ directories: Directories) throws -> [PichiPublicationOutboxRecord] {
        let duplicated = dup(directories.pending)
        guard duplicated >= 0, let stream = fdopendir(duplicated) else {
            if duplicated >= 0 { Darwin.close(duplicated) }
            throw PichiPublicationOutboxFailure.unavailable
        }
        defer { closedir(stream) }
        var records: [PichiPublicationOutboxRecord] = [], entries = 0, bytes = 0
        // dup shares an offset; explicitly rewind every bounded enumeration.
        rewinddir(stream)
        errno = 0
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            entries += 1
            guard entries <= Self.maximumPendingRecords, name.hasSuffix(".json"),
                  let id = UUID(uuidString: String(name.dropLast(5))), self.name(id) == name,
                  let pending = try self.read(id, directory: directories.pending) else { throw PichiPublicationOutboxFailure.corruptRecord }
            if let settled = try self.read(id, directory: directories.settled) {
                guard [.accepted, .withheld, .conflict, .retired].contains(settled.state), self.sameSource(pending, settled) else {
                    throw PichiPublicationOutboxFailure.corruptRecord
                }
                guard unlinkat(directories.pending, name, 0) == 0, fsync(directories.pending) == 0 else {
                    throw PichiPublicationOutboxFailure.unavailable
                }
            } else {
                guard ![.accepted, .withheld, .conflict, .retired].contains(pending.state) else { throw PichiPublicationOutboxFailure.corruptRecord }
                bytes += pending.transcriptBytes?.count ?? 0
                guard bytes <= Self.maximumPendingBytes else { throw PichiPublicationOutboxFailure.corruptRecord }
                records.append(pending)
            }
            errno = 0
        }
        guard errno == 0 else { throw PichiPublicationOutboxFailure.unavailable }
        return records
    }

    private func read(_ id: UUID, directory: Int32) throws -> PichiPublicationOutboxRecord? {
        let fd = openat(directory, self.name(id), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw PichiPublicationOutboxFailure.invalidStorage
        }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0, info.st_size > 0,
              info.st_size <= Self.maximumRecordBytes + MeetingRecordingCipher.envelopeOverhead else { throw PichiPublicationOutboxFailure.corruptRecord }
        do {
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            var bytes = Data()
            let maximumReadBytes = Self.maximumRecordBytes + MeetingRecordingCipher.envelopeOverhead
            while bytes.count <= maximumReadBytes {
                try Task.checkCancellation()
                let next = try handle.read(upToCount: maximumReadBytes + 1 - bytes.count) ?? Data()
                if next.isEmpty { break }
                bytes.append(next)
            }
            guard bytes.count == info.st_size, bytes.count <= maximumReadBytes else { throw PichiPublicationOutboxFailure.corruptRecord }
            let encrypted = MeetingRecordingCipher.isEncryptedEnvelope(bytes)
            if encrypted {
                guard let cipher, cipher.profileID == profile.id else { throw PichiPublicationOutboxFailure.unavailable }
                bytes = try cipher.open(bytes, sessionID: id, artifactKind: .publicationOutbox,
                    maximumPlaintextBytes: Self.maximumRecordBytes)
            }
            guard bytes.count <= Self.maximumRecordBytes else { throw PichiPublicationOutboxFailure.corruptRecord }
            let record = try JSONDecoder().decode(PichiPublicationOutboxRecord.self, from: bytes)
            guard encrypted || record.requiresEncryptedPersistence != true else { throw PichiPublicationOutboxFailure.invalidStorage }
            try self.validate(record, id: id)
            return record
        } catch is CancellationError { throw CancellationError() }
        catch let failure as PichiPublicationOutboxFailure { throw failure }
        catch { throw PichiPublicationOutboxFailure.corruptRecord }
    }

    private func commit(_ record: PichiPublicationOutboxRecord, _ directories: Directories) throws {
        try self.validate(record, id: record.sessionID)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var bytes = try encoder.encode(record)
        guard bytes.count <= Self.maximumRecordBytes else { throw PichiPublicationOutboxFailure.invalidSource }
        if record.requiresEncryptedPersistence == true {
            guard let cipher, cipher.profileID == profile.id else { throw PichiPublicationOutboxFailure.unavailable }
            bytes = try cipher.seal(bytes, sessionID: record.sessionID, artifactKind: .publicationOutbox,
                maximumPlaintextBytes: Self.maximumRecordBytes)
        }
        let terminal = [.accepted, .withheld, .conflict, .retired].contains(record.state)
        let destination = terminal ? directories.settled : directories.pending
        let temporary = ".write-" + UUID().uuidString + ".tmp"
        let fd = openat(directories.root, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw PichiPublicationOutboxFailure.unavailable }
        defer { Darwin.close(fd); unlinkat(directories.root, temporary, 0) }
        do {
            #if os(iOS)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: profile.rootDirectory.appendingPathComponent("CloudPublication/OutboxV1/" + temporary).path)
            #endif
            try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: bytes)
            guard fsync(fd) == 0 else { throw PichiPublicationOutboxFailure.unavailable }
            try Task.checkCancellation()
            guard renameat(directories.root, temporary, destination, self.name(record.sessionID)) == 0,
                  fsync(destination) == 0, fsync(directories.root) == 0 else { throw PichiPublicationOutboxFailure.unavailable }
            guard try self.read(record.sessionID, directory: destination) == record else { throw PichiPublicationOutboxFailure.unavailable }
            if terminal {
                guard unlinkat(directories.pending, self.name(record.sessionID), 0) == 0 || errno == ENOENT else {
                    throw PichiPublicationOutboxFailure.unavailable
                }
                guard fsync(directories.pending) == 0 else { throw PichiPublicationOutboxFailure.unavailable }
            }
        } catch is CancellationError { throw CancellationError() }
        catch let failure as PichiPublicationOutboxFailure { throw failure }
        catch { throw PichiPublicationOutboxFailure.unavailable }
    }
}
