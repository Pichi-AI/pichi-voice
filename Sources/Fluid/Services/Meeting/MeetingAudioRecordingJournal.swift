import Foundation

/// Self-describing capture metadata is stored inside its CAF as well as in the optional
/// journal. A damaged index must not orphan PCM or require guessing its clock or provenance.
nonisolated struct MeetingAudioRecoveryCapsule: Codable, Sendable {
    var trackID: MeetingAudioTrackID
    var kind: MeetingAudioTrackKind
    var chunk: MeetingAudioChunk
    var sessionID: MeetingSessionID? = nil
    var captureEras: [MeetingCaptureEra]? = nil
}

/// Optional persistence has one active snapshot and one coalesced successor, never one task
/// per PCM packet. PCM handles are closed before submission. Only this worker hashes/syncs
/// files, appends per-chunk recovery records, and updates the small track header. The complete
/// compatibility manifest is written once at Stop. Failure never deletes captured audio.
final nonisolated class MeetingAudioRecordingJournal: @unchecked Sendable {
    enum Operation: Sendable { case manifest, intent, checkpoint, capture, finalize, terminal }
    typealias Hook = @Sendable (Operation) throws -> Void
    typealias Completion = @Sendable (Result<Void, Error>) -> Void
    struct Snapshot: Sendable {
        var track: MeetingAudioTrack
        var intent: MeetingAudioChunkLedgerIntent?
        var checkpoint: MeetingAudioChunkLedgerCheckpoint?
        var final: Bool = false
    }
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "ai.pichi.meeting.capture-journal", qos: .utility)
    private let directory: URL
    private let ledger: MeetingAudioChunkLedgerStore
    private let hook: Hook?
    private let delivery: @Sendable ([MeetingAudioChunk], Error?, [Completion]) -> Void
    private var pending: Snapshot?
    private var completions: [Completion] = []
    private var running = false
    private var finishing = false
    private var recordedThrough = -1
    private var pendingRecovery = Set<UUID>()
    // The writer appends chunks in place. A checkpoint need not revisit a settled prefix.
    // This is an array count, independent of gaps in the recorded sequence numbers.
    private var settledCount = 0
    /// The last header (a track without chunks) that reached the disk. Guarded by `lock`.
    private var persistedHeader: MeetingAudioTrack?

    init(directory: URL, hook: Hook? = nil,
         delivery: @escaping @Sendable ([MeetingAudioChunk], Error?, [Completion]) -> Void) {
        self.directory = directory
        self.ledger = MeetingAudioChunkLedgerStore(sessionDirectory: directory)
        self.hook = hook
        self.delivery = delivery
    }

    func submit(_ snapshot: Snapshot, completion: Completion? = nil) {
        let (start, rejected) = self.lock.withLock { () -> (Bool, Bool) in
            guard !self.finishing || snapshot.final else { return (false, completion != nil) }
            if snapshot.final { self.finishing = true }
            self.pending = snapshot
            // The one terminal receipt has its own reserved slot. Backpressure on optional
            // acknowledgements cannot let Stop return while file/journal work is still owned.
            let rejected = completion != nil && self.completions.count >= 128 && !snapshot.final
            if let completion, !rejected { self.completions.append(completion) }
            guard !self.running else { return (false, rejected) }
            self.running = true
            return (true, rejected)
        }
        if rejected { completion?(.failure(MeetingAudioChunkLedgerError.durabilityFailure("metadata acknowledgements saturated"))) }
        if start { self.queue.async { self.drain() } }
    }

    private func drain() {
        while let (snapshot, callbacks) = self.lock.withLock({ () -> (Snapshot, [Completion])? in
            guard let snapshot = self.pending else { self.running = false; return nil }
            self.pending = nil
            let callbacks = self.completions
            self.completions.removeAll(keepingCapacity: true)
            return (snapshot, callbacks)
        }) {
            let result = self.persist(snapshot)
            self.delivery(result.chunks, result.error, callbacks)
        }
    }

    private func persist(_ snapshot: Snapshot) -> (chunks: [MeetingAudioChunk], error: Error?) {
        var failure: Error?
        var track = snapshot.track
        var updates: [MeetingAudioChunk] = []
        // A header failure closes transcription admission, not audio intake. Still finalize
        // already captured files, and retry metadata on the next coalesced snapshot or Stop.
        do { try self.writeManifest(track, includeChunks: false) } catch { failure = failure ?? error }
        if let intent = snapshot.intent {
            do { try self.hook?(.intent); try self.ledger.writeIntent(intent) } catch { failure = failure ?? error }
        }
        if let checkpoint = snapshot.checkpoint {
            do { try self.hook?(.checkpoint); try self.ledger.writeCheckpoint(checkpoint, for: checkpoint.chunkID) }
            catch { failure = failure ?? error }
        }
        let recovered: [UUID: MeetingAudioChunk]
        if snapshot.final {
            recovered = Dictionary((try? self.ledger.readCaptures(trackID: track.id, kind: track.kind))?.map { ($0.id, $0) } ?? [], uniquingKeysWith: { first, _ in first })
        } else { recovered = [:] }
        // At Stop a journal receipt may still be travelling back to the writer, so reconcile
        // the entire final snapshot against the ledger, including already settled records.
        let first = snapshot.final ? 0 : min(self.settledCount, track.chunks.count)
        for index in first..<track.chunks.count {
            var chunk = track.chunks[index]
            if chunk.sequence <= self.recordedThrough, !self.pendingRecovery.contains(chunk.id) {
                if snapshot.final, chunk.finalizationState == .writing,
                   let saved = recovered[chunk.id] {
                    track.chunks[index] = saved; updates.append(saved)
                }
                continue
            }
            if chunk.finalizationState == .writing {
                do {
                    try self.hook?(.finalize)
                    // Nothing follows the last snapshot: what the disk did not take by now is lost, the rest is kept.
                    chunk = try chunk.recovered(in: self.directory, isRecovering: snapshot.final)
                } catch MeetingRecordingContainer.Failure.notYetWritten where !snapshot.final {
                    // Its last packets come with the sound that follows; the next snapshot finds them.
                } catch { failure = failure ?? error }
            }
            if snapshot.final, chunk.lacksSound(of: track.chunks[index]) { track.health.droppedSampleCount += 1 }
            // Even a not-yet-verified partial has an exact recovery extent and clock. It is
            // never admitted to inference until recovery independently validates the container.
            var captureRecorded = false
            do {
                try self.hook?(.capture)
                try self.ledger.writeCapture(.init(trackID: track.id, kind: track.kind, chunk: chunk))
                self.recordedThrough = max(self.recordedThrough, chunk.sequence)
                if chunk.finalizationState == .writing { self.pendingRecovery.insert(chunk.id) }
                else { self.pendingRecovery.remove(chunk.id) }
                captureRecorded = true
            } catch {
                // A later chunk can succeed in this same batch. Its sequence must not
                // let recordedThrough hide the earlier write failure on the next retry.
                self.pendingRecovery.insert(chunk.id)
                failure = failure ?? error
            }
            // The ready terminal is an optional acknowledgement of PCM and a capture record that are
            // already durable. Its failure is logged once and never fails the journal or keeps the
            // chunk pending, so later metadata completions and the Stop receipt still succeed.
            if captureRecorded, chunk.finalizationState == .finalized {
                do { try self.hook?(.terminal); try self.ledger.publishReadyTerminal(for: chunk) }
                catch {
                    DebugLogger.shared.warning("Ready terminal for chunk \(chunk.sequence) was not published: errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))",
                                               source: "MeetingAudioRecordingJournal")
                }
            }
            // Only the final manifest needs a modified copy of the complete chunk array.
            if snapshot.final { track.chunks[index] = chunk }
            updates.append(chunk)
        }
        if snapshot.final {
            do { try self.writeManifest(track, includeChunks: true) } catch { failure = failure ?? error }
        } else if failure == nil, self.pendingRecovery.isEmpty {
            self.settledCount = track.chunks.count
        }
        return (updates, failure)
    }

    /// Writes the track header on the calling thread, before the first snapshot is submitted, so a
    /// writer that exists also has its header on disk. Capture never depends on the header, so the
    /// caller may ignore a thrown error: the first coalesced snapshot retries the write and reports it.
    func writeInitialHeader(_ track: MeetingAudioTrack) throws {
        assert(self.lock.withLock { !self.running && self.pending == nil && !self.finishing },
               "The initial header must be written before the first snapshot is submitted")
        try self.writeManifestFile(track, includeChunks: false)
    }

    private func writeManifest(_ track: MeetingAudioTrack, includeChunks: Bool) throws {
        try self.hook?(.manifest)
        try self.writeManifestFile(track, includeChunks: includeChunks)
    }

    private func writeManifestFile(_ track: MeetingAudioTrack, includeChunks: Bool) throws {
        var value = track
        if !includeChunks {
            value.chunks = []
            // A header that is already on disk is not rewritten; nothing changes for readers or recovery.
            if self.lock.withLock({ self.persistedHeader }) == value { return }
        }
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(value)
        let url = self.directory.appendingPathComponent("tracks/\(track.kind.rawValue)/track.json")
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: url.path)
        self.lock.withLock { self.persistedHeader = includeChunks ? nil : value }
    }
}

nonisolated extension MeetingAudioChunkLedgerStore {
    /// The ledger's ready terminal for a chunk whose capture was independently verified. Intent and
    /// checkpoint are coalesced per snapshot, so the checkpoint is completed from the verified
    /// extent. A chunk without a recorded intent has no ledger entry to terminate and is skipped.
    func publishReadyTerminal(for chunk: MeetingAudioChunk) throws {
        guard let frames = chunk.captureAnalysisAsset?.frameCount, frames > 0,
              try self.readIntent(for: chunk.id) != nil,
              try self.readTerminal(for: chunk.id) == nil else { return }
        let checkpoint = try self.readCheckpoint(for: chunk.id)
        if checkpoint?.expectedFrames != frames || checkpoint?.writtenFrames != frames {
            try self.writeCheckpoint(.init(chunkID: chunk.id, expectedFrames: frames, writtenFrames: frames,
                lastCanonicalPTS: chunk.presentationEnd, updatedAt: Date()), for: chunk.id)
        }
        try self.writeTerminal(.init(chunkID: chunk.id, status: .ready, updatedAt: Date(), detail: nil), for: chunk.id)
    }
}
