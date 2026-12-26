@preconcurrency import AVFoundation
import Foundation
#if os(macOS)
import IOKit.ps
#endif

/// Pichi: while someone holds one, the captured files of that recording stay on disk.
final nonisolated class MeetingAudioReading: @unchecked Sendable {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var counts: [MeetingSessionID: Int] = [:]
    private let sessionID: MeetingSessionID

    /// Take it before the recording is looked up, so the paths found stay valid.
    init(_ sessionID: MeetingSessionID) {
        self.sessionID = sessionID
        Self.lock.withLock { Self.counts[sessionID, default: 0] += 1 }
    }

    deinit {
        Self.lock.withLock {
            let left = (Self.counts[self.sessionID] ?? 1) - 1
            Self.counts[self.sessionID] = left > 0 ? left : nil
        }
    }

    /// Readers take the same lock before resolving paths. Keep the final check and the two video unlinks together.
    static func whileIdle(_ sessionID: MeetingSessionID, _ operation: () throws -> Void) throws {
        try self.lock.withLock {
            guard self.counts[sessionID] == nil else { throw CocoaError(.fileWriteNoPermission) }
            try operation()
        }
    }

    static func isActive(_ sessionID: MeetingSessionID) -> Bool {
        self.lock.withLock { self.counts[sessionID] != nil }
    }
}

nonisolated enum MeetingAudioCompactorError: Error {
    case unreadableCapture, encodingUnavailable, copyDiffers
}

/// Pichi: file work of keeping a finished recording small. Uncompressed sound takes 230 MB an hour,
/// its AAC copy about 23 MB. Capture and transcription always use the uncompressed sound; a copy
/// takes its place only after it was read back and compared with it.
nonisolated enum MeetingAudioCompactor {
    static let bitRates = [48_000, 32_000]
    private static let blockFrames: AVAudioFrameCount = 32_768

    /// Makes the missing copies and records each one in the chunk ledger as soon as it is verified,
    /// so stopping at any point loses one file of work and no sound. Captures are not touched here.
    /// `pause` runs after each file with the time it took and throws to stop there.
    /// The result holds only copies whose content is proven, so their captures may go.
    static func makeCopies(
        of session: MeetingSession, in directory: URL,
        pause: @Sendable (Duration) async throws -> Void
    ) async throws -> [MeetingAudioChunkID: MeetingAudioAsset] {
        let ledger = MeetingAudioChunkLedgerStore(sessionDirectory: directory)
        var copies: [MeetingAudioChunkID: MeetingAudioAsset] = [:]
        for track in session.audioTracks {
            // A track that is done costs no reading of its files at every launch.
            // Neither does one that was compressed while it was recorded.
            guard track.chunks.contains(where: {
                $0.captureAnalysisAsset?.encoding == .linearPCMFloat32CAFV1
                    && ($0.captureAnalysisAsset?.presence == .ready || self.hasCapture($0, in: directory))
            }) else { continue }
            let recorded = Dictionary((try ledger.readCaptures(trackID: track.id, kind: track.kind)).map { ($0.id, $0) },
                                      uniquingKeysWith: { first, _ in first })
            for listed in track.chunks {
                try Task.checkCancellation()
                var chunk = recorded[listed.id] ?? listed
                if let copy = chunk.compactAudio {
                    if try self.isWhole(copy, in: directory) { copies[chunk.id] = copy; continue }
                    guard self.hasCapture(chunk, in: directory) else { continue }
                    chunk.captureAnalysisAsset?.presence = .ready
                    chunk.playbackArchiveAsset = nil
                }
                // Sound that is still a recovery input, already lost or of an older format stays as it is.
                guard chunk.finalizationState == .finalized, let capture = chunk.captureAnalysisAsset, capture.presence == .ready,
                      capture.encoding == .linearPCMFloat32CAFV1, capture.validationIssues().isEmpty else { continue }
                let started = ContinuousClock.now
                do {
                    let copy = try autoreleasepool { try self.encode(capture, in: directory) }
                    try Task.checkCancellation()
                    guard let compact = chunk.replacingCapture(with: copy) else { throw MeetingAudioCompactorError.copyDiffers }
                    try ledger.writeCapture(.init(trackID: track.id, kind: track.kind, chunk: compact))
                    copies[chunk.id] = copy
                } catch {
                    try Task.checkCancellation()
                    // This minute stays as it was recorded; the others do not depend on it.
                    DebugLogger.shared.warning("Audio file \(chunk.sequence) of \(session.id) stays uncompressed: errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))",
                                               source: "MeetingAudioCompactor")
                }
                try await pause(started.duration(to: .now))
            }
            try self.updateTrackManifest(track, copies: copies, in: directory)
        }
        return copies
    }

    private static func hasCapture(_ chunk: MeetingAudioChunk, in directory: URL) -> Bool {
        guard let capture = chunk.captureAnalysisAsset, capture.encoding == .linearPCMFloat32CAFV1,
              let url = try? MeetingChunkPathConfinement.containedURL(sessionDirectory: directory, relativePath: capture.relativeFilePath)
        else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    private static func isWhole(_ copy: MeetingAudioAsset, in directory: URL) throws -> Bool {
        guard (try? self.size(of: copy.relativeFilePath, in: directory)) == copy.byteCount else { return false }
        let url = try MeetingChunkPathConfinement.containedURL(sessionDirectory: directory, relativePath: copy.relativeFilePath)
        let hash = MeetingChunkPathConfinement.sha256Hex(contentsOf: url)
        try Task.checkCancellation()
        return hash != nil && hash == copy.sha256?.lowercased()
    }

    /// Captured files that a verified copy has replaced and that are still on disk.
    static func replacedCaptures(of session: MeetingSession, in directory: URL, by proven: [MeetingAudioChunkID: MeetingAudioAsset]) -> [URL] {
        session.audioTracks.flatMap(\.chunks).compactMap { chunk in
            guard let copy = chunk.compactAudio, copy == proven[chunk.id], let capture = chunk.captureAnalysisAsset,
                  capture.relativeFilePath != copy.relativeFilePath,
                  (try? self.size(of: copy.relativeFilePath, in: directory)) == copy.byteCount,
                  let url = try? MeetingChunkPathConfinement.containedURL(sessionDirectory: directory, relativePath: capture.relativeFilePath),
                  FileManager.default.fileExists(atPath: url.path) else { return nil }
            return url
        }
    }

    /// One AAC file beside the capture, with exactly its frames.
    static func encode(_ capture: MeetingAudioAsset, in directory: URL) throws -> MeetingAudioAsset {
        let source = try MeetingChunkPathConfinement.containedURL(sessionDirectory: directory, relativePath: capture.relativeFilePath)
        guard MeetingChunkPathConfinement.sha256Hex(contentsOf: source) == capture.sha256?.lowercased() else {
            try Task.checkCancellation()
            throw MeetingAudioCompactorError.unreadableCapture
        }
        let path = (capture.relativeFilePath as NSString).deletingPathExtension + ".m4a"
        let destination = try MeetingChunkPathConfinement.containedURL(sessionDirectory: directory, relativePath: path)
        let working = destination.deletingPathExtension().appendingPathExtension("compact-tmp.m4a")
        defer { try? FileManager.default.removeItem(at: working) }
        var failure: Error = MeetingAudioCompactorError.encodingUnavailable
        for bitRate in self.bitRates {
            try? FileManager.default.removeItem(at: working)
            do {
                // Closing the file writes its index, so the writer must be gone before the file is read.
                try autoreleasepool { try self.write(source, to: working, bitRate: bitRate) }
                try self.compare(working, with: source, capture: capture)
                try self.copyProtection(from: source, to: working)
                let handle = try FileHandle(forUpdating: working)
                defer { try? handle.close() }
                guard fcntl(handle.fileDescriptor, F_FULLFSYNC) == 0 else { throw CocoaError(.fileWriteUnknown) }
                guard let hash = MeetingChunkPathConfinement.sha256Hex(contentsOf: working),
                      let size = (try FileManager.default.attributesOfItem(atPath: working.path)[.size] as? NSNumber)?.int64Value
                else { throw MeetingAudioCompactorError.encodingUnavailable }
                guard rename(working.path, destination.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
                // The capture is removed later, so the new name must not depend on the order of disk writes.
                let folder = open(destination.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY)
                guard folder >= 0 else { throw CocoaError(.fileWriteUnknown) }
                defer { close(folder) }
                guard fsync(folder) == 0 else { throw CocoaError(.fileWriteUnknown) }
                return .init(role: .playbackArchive, encoding: .aacLCM4AV1, presence: .ready, relativeFilePath: path,
                             byteCount: size, sha256: hash, sampleRate: capture.sampleRate, channelCount: capture.channelCount,
                             frameCount: capture.frameCount, sourceAssetSHA256: capture.sha256)
            } catch is CancellationError { throw CancellationError() } catch { failure = error }
        }
        throw failure
    }

    private static func write(_ source: URL, to destination: URL, bitRate: Int) throws {
        let input = try AVAudioFile(forReading: source)
        let format = input.processingFormat
        let output = try AVAudioFile(forWriting: destination, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: Int(format.channelCount), AVEncoderBitRateKey: bitRate * Int(format.channelCount),
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: self.blockFrames) else {
            throw MeetingAudioCompactorError.encodingUnavailable
        }
        while input.framePosition < input.length {
            try Task.checkCancellation()
            try input.read(into: buffer)
            guard buffer.frameLength > 0 else { throw MeetingAudioCompactorError.unreadableCapture }
            try output.write(from: buffer)
        }
    }

    /// The copy has the same frames at the same places. AAC changes samples a little: over half an hour of
    /// real meetings the difference held at most 3% of the energy of any second. A shift, a gap or silence
    /// instead of speech leaves a difference as large as the sound itself, and each second is judged alone.
    static func compare(_ copy: URL, with source: URL, capture: MeetingAudioAsset) throws {
        let expected = try AVAudioFile(forReading: source), actual = try AVAudioFile(forReading: copy)
        let format = actual.processingFormat
        guard actual.length == expected.length, actual.length == capture.frameCount,
              format.commonFormat == .pcmFormatFloat32, format.sampleRate == capture.sampleRate,
              Int(format.channelCount) == capture.channelCount, !format.isInterleaved,
              expected.processingFormat.commonFormat == .pcmFormatFloat32, !expected.processingFormat.isInterleaved,
              expected.processingFormat.sampleRate == format.sampleRate, expected.processingFormat.channelCount == format.channelCount,
              let left = AVAudioPCMBuffer(pcmFormat: expected.processingFormat, frameCapacity: AVAudioFrameCount(format.sampleRate)),
              let right = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(format.sampleRate))
        else { throw MeetingAudioCompactorError.copyDiffers }
        while expected.framePosition < expected.length {
            try Task.checkCancellation()
            try expected.read(into: left)
            try self.fill(right, from: actual, frames: left.frameLength)
            guard left.frameLength > 0, let a = left.floatChannelData, let b = right.floatChannelData else {
                throw MeetingAudioCompactorError.copyDiffers
            }
            // A loud channel must not hide the loss of a quieter speaker on the other channel.
            let quiet = Double(left.frameLength) * 1e-8
            for channel in 0..<Int(format.channelCount) {
                var sound = 0.0, difference = 0.0
                for frame in 0..<Int(left.frameLength) {
                    let value = Double(a[channel][frame]), delta = value - Double(b[channel][frame])
                    sound += value * value
                    difference += delta * delta
                }
                guard difference <= max(sound * 0.25, quiet) else { throw MeetingAudioCompactorError.copyDiffers }
            }
        }
    }

    /// A read may return fewer frames than asked for.
    private static func fill(_ buffer: AVAudioPCMBuffer, from file: AVAudioFile, frames: AVAudioFrameCount) throws {
        guard let part = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames),
              let target = buffer.floatChannelData else { throw MeetingAudioCompactorError.copyDiffers }
        buffer.frameLength = 0
        while buffer.frameLength < frames {
            try file.read(into: part, frameCount: frames - buffer.frameLength)
            guard part.frameLength > 0, let samples = part.floatChannelData else { throw MeetingAudioCompactorError.copyDiffers }
            for channel in 0..<Int(part.format.channelCount) {
                (target[channel] + Int(buffer.frameLength)).update(from: samples[channel], count: Int(part.frameLength))
            }
            buffer.frameLength += part.frameLength
        }
    }

    /// A copy is as private as the capture it replaces.
    private static func copyProtection(from source: URL, to copy: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
        var kept: [FileAttributeKey: Any] = [.posixPermissions: attributes[.posixPermissions] ?? NSNumber(value: Int16(0o600))]
        if let protection = attributes[.protectionKey] { kept[.protectionKey] = protection }
        try FileManager.default.setAttributes(kept, ofItemAtPath: copy.path)
    }

    private static func size(of path: String, in directory: URL) throws -> Int64 {
        let url = try MeetingChunkPathConfinement.containedURL(sessionDirectory: directory, relativePath: path)
        return (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? -1
    }

    /// The list beside the files is the fallback of an unreadable ledger, so it names the copies too.
    private static func updateTrackManifest(_ track: MeetingAudioTrack, copies: [MeetingAudioChunkID: MeetingAudioAsset], in directory: URL) throws {
        let url = directory.appendingPathComponent("tracks/\(track.kind.rawValue)/track.json")
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: url), var saved = try? decoder.decode(MeetingAudioTrack.self, from: data),
              saved.id == track.id, saved.replaceCaptures(with: copies) else { return }
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(saved).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: url.path)
    }
}

/// Pichi: keeps finished recordings small, one after another, while nothing records or transcribes.
/// On the Mac it then has the file system compress the recognition results.
/// The list comes from the retention sweep, which reads the history at launch and after each recording.
@MainActor
final class MeetingAudioCompaction {
    /// The missing part of a transcript may be asked for again soon, and the uncompressed sound serves that best.
    static let incompleteDelay: TimeInterval = 24 * 60 * 60

    private let capturesAtOnce = 50
    private let store: any MeetingSessionStoring
    private let isAllowed: @MainActor () -> Bool
    /// Nothing else works on this recording.
    private let isFree: @MainActor (MeetingSessionID) -> Bool
    private let saved: @MainActor (MeetingSession) -> Void
    private let rest: @Sendable (Duration) async throws -> Void
    private let retryDelay: Duration
    /// The Mac also compacts recordings made before this existed.
    private let includesEarlier: Bool
    private let compressResults: @Sendable (URL) async -> Void
    /// Only what is needed to find a recording again: a history with its transcripts takes hundreds of megabytes.
    private struct Waiting { let id: MeetingSessionID, startedAt: Date, owner: MeetingProfileOwnership? }

    /// The store normally supplies newest first. Keep just the names we need, and advance
    /// the slice instead of scanning and shifting the whole library after each recording.
    private struct WaitingList {
        private var entries: ArraySlice<Waiting> = []
        var first: Waiting? { self.entries.first }
        var isEmpty: Bool { self.entries.isEmpty }

        mutating func replace(_ sessions: [MeetingSession], accepting: (MeetingSession) -> Bool) {
            var ordered = true
            var items: [Waiting] = []
            for session in sessions where accepting(session) {
                if let last = items.last, last.startedAt < session.startedAt { ordered = false }
                items.append(Waiting(id: session.id, startedAt: session.startedAt, owner: session.profileOwnership))
            }
            if !ordered { items.sort { $0.startedAt > $1.startedAt } }
            var seen = Set<MeetingSessionID>()
            items.removeAll { !seen.insert($0.id).inserted }
            self.entries = items[...]
        }

        mutating func remove(_ id: MeetingSessionID, postponing: Bool = false) {
            // The list can be replaced during an awaited store read. Never drop its new head.
            guard let index = self.entries.firstIndex(where: { $0.id == id }) else { return }
            let item = index == self.entries.startIndex ? self.entries.removeFirst() : self.entries.remove(at: index)
            if postponing { self.entries.append(item) }
            // Bound the backing storage even if a busy recording keeps rotating for hours.
            if self.entries.isEmpty {
                self.entries = []
            } else if self.entries.startIndex > self.entries.count {
                self.entries = Array(self.entries)[...]
            }
        }
    }

    private var wanted = WaitingList()
    /// Finished meetings whose result files were not looked at since the app started.
    private var withResults = WaitingList()
    private var finished: Set<MeetingSessionID> = []
    private var lookedAt: Set<MeetingSessionID> = []
    private var work: Task<Void, Never>?
    private var fileWork: Task<FileResult, any Error>?
    private var resultWork: Task<Void, Never>?
    private var current: MeetingSessionID?

    private struct FileResult: Sendable {
        let copies: [MeetingAudioChunkID: MeetingAudioAsset]
        let leavesCaptures: Bool
    }

    init(
        store: any MeetingSessionStoring,
        isAllowed: @escaping @MainActor () -> Bool,
        isFree: @escaping @MainActor (MeetingSessionID) -> Bool,
        saved: @escaping @MainActor (MeetingSession) -> Void,
        // iPadOS ends an app in the background whose thread works more than 60% of 15 seconds.
        rest: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0 * 1.5) },
        retryDelay: Duration = .seconds(5),
        includesEarlier: Bool = false,
        compressResults: @escaping @Sendable (URL) async -> Void = { await MeetingResultFileCompression.compressResults(in: $0) }
    ) {
        self.store = store
        self.isAllowed = isAllowed
        self.isFree = isFree
        self.saved = saved
        self.rest = rest
        self.retryDelay = retryDelay
        self.includesEarlier = includesEarlier
        self.compressResults = compressResults
    }

    static func wants(_ session: MeetingSession, includesEarlier: Bool = false, now: Date = Date()) -> Bool {
        guard session.retention.compactsAudio ?? includesEarlier, session.retention.audioDeletedAt == nil, session.state == .completed else { return false }
        // The maintenance list already knows which recordings were compressed during capture.
        // Skip their transcript read, but keep mixed recordings with a CAF fallback in the queue.
        guard session.audioTracks.contains(where: { track in
            track.chunks.contains { chunk in
                chunk.finalizationState != .finalized || chunk.captureAnalysisAsset?.presence != .ready || chunk.captureAnalysisAsset?.encoding != .aacLCRecordingV1
            }
        }) else { return false }
        return !session.hasIncompleteTranscriptCoverage
            || now.timeIntervalSince(session.endedAt ?? session.startedAt) >= self.incompleteDelay
    }

    var isWorking: Bool { self.work != nil }

    #if os(macOS)
    /// The first pass over a large history takes a while, so it waits for the charger and for a cool Mac.
    static func hasPower(_ heat: ProcessInfo.ThermalState, onBattery: Bool) -> Bool {
        !onBattery && (heat == .nominal || heat == .fair)
    }

    static var isOnBattery: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return false }
        return source as String == kIOPSBatteryPowerValue
    }
    #endif

    func consider(_ sessions: [MeetingSession], keepsSound: Bool = true) {
        self.wanted.replace(sessions) { keepsSound && !self.finished.contains($0.id) && Self.wants($0, includesEarlier: self.includesEarlier) }
        #if os(macOS)
        self.withResults.replace(sessions) { !self.lookedAt.contains($0.id) && $0.state == .completed && $0.resultSidecarReference != nil }
        #endif
        self.run()
    }

    private func run() {
        guard self.work == nil, !self.wanted.isEmpty || !self.withResults.isEmpty else { return }
        self.work = Task { @MainActor [weak self] in
            while !Task.isCancelled, let delay = await self?.step() { try? await Task.sleep(for: delay) }
            self?.work = nil
        }
    }

    /// A recording is starting. The file in work is made again after it.
    func interrupt() {
        self.fileWork?.cancel()
        self.resultWork?.cancel()
    }

    /// Joins the work on this recording before its files are deleted. The others go on.
    func remove(_ id: MeetingSessionID) async {
        self.wanted.remove(id)
        self.withResults.remove(id)
        guard self.current == id else { return }
        await self.stopWork()
        self.run()
    }

    /// The profile is being left or the app is ending.
    func forget() async {
        self.wanted = WaitingList()
        self.withResults = WaitingList()
        self.finished = []
        self.lookedAt = []
        await self.stopWork()
    }

    private func stopWork() async {
        let work = self.work
        work?.cancel()
        await work?.value
    }

    /// Works on the next recording and returns how long to wait before looking again, nil when nothing is left.
    private func step() async -> Duration? {
        guard let next = self.wanted.first else { return await self.compressNextResults() }
        guard self.isAllowed() else { return self.retryDelay }
        guard await self.compactNext(next) else {
            let delay = self.postpone(next)
            guard !Task.isCancelled else { return nil }
            // A recording that stays open does not hold up the results of all the others.
            return await self.compressNextResults() ?? delay
        }
        self.wanted.remove(next.id)
        return .zero
    }

    /// False when this recording has to be looked at again later.
    private func compactNext(_ next: Waiting) async -> Bool {
        guard self.isFree(next.id) else { return false }
        self.current = next.id
        defer { self.current = nil }
        do {
            guard try await self.compact(next) else { return false }
            self.finished.insert(next.id)
        } catch {
            if error is CancellationError { return false }
            DebugLogger.shared.warning("Recording \(next.id) stays uncompressed: errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))", source: "MeetingAudioCompaction")
        }
        return true
    }

    /// Result files never change once written, so only a deletion has to wait for this.
    private func compressNextResults() async -> Duration? {
        guard let next = self.withResults.first else { return nil }
        guard self.isAllowed(), self.isFree(next.id) else {
            self.withResults.remove(next.id, postponing: true)
            return self.retryDelay
        }
        self.current = next.id
        defer { self.current = nil }
        if let directory = try? await self.directory(of: next.id, owner: next.owner) {
            // Something may have started or ended while the folder was looked up.
            guard !Task.isCancelled, self.isAllowed() else { return self.retryDelay }
            let compressResults = self.compressResults
            let resultWork = Task { await compressResults(directory) }
            self.resultWork = resultWork
            await withTaskCancellationHandler { await resultWork.value } onCancel: { resultWork.cancel() }
            self.resultWork = nil
            guard !resultWork.isCancelled else { return self.retryDelay }
        }
        guard !Task.isCancelled else { return nil }
        self.lookedAt.insert(next.id)
        self.withResults.remove(next.id)
        return .zero
    }

    /// One recording that is busy or being played does not hold up the others.
    private func postpone(_ session: Waiting) -> Duration {
        self.wanted.remove(session.id, postponing: true)
        return self.retryDelay
    }

    /// False when the rest has to wait: a recording or transcription has begun, or someone reads the files.
    private func compact(_ listed: Waiting) async throws -> Bool {
        let id = listed.id, owner = listed.owner
        guard let session = try await self.store.loadTranscript(id: id), Self.wants(session, includesEarlier: self.includesEarlier),
              owner.map({ $0.matchesPersistedOwner(session.profileOwnership) }) ?? true,
              let directory = try await self.directory(of: id, owner: owner) else { return true }
        let rest = self.rest
        // A retry or a queued transcription has no call to interrupt(), so each file asks again.
        let mayGoOn: @MainActor @Sendable () -> Bool = { [weak self] in self.map { $0.isAllowed() && $0.isFree(id) } ?? false }
        // Something may have started during the reads above, before there was any work to interrupt.
        guard mayGoOn() else { return false }
        let fileWork = Task.detached(priority: .utility) {
            let copies = try await MeetingAudioCompactor.makeCopies(of: session, in: directory) { spent in
                guard await mayGoOn() else { throw CancellationError() }
                try await rest(spent)
                guard await mayGoOn() else { throw CancellationError() }
            }
            var kept = session
            _ = kept.keepCompactAudio(copies)
            return FileResult(copies: copies,
                              leavesCaptures: !MeetingAudioCompactor.replacedCaptures(of: kept, in: directory, by: copies).isEmpty)
        }
        self.fileWork = fileWork
        defer { self.fileWork = nil }
        let result = try await withTaskCancellationHandler { try await fileWork.value } onCancel: { fileWork.cancel() }
        try Task.checkCancellation()
        guard self.isAllowed(), self.isFree(id) else { return false }
        if !result.copies.isEmpty {
            guard let kept = try await self.store.keepCompactAudio(result.copies, for: id, expectedOwnership: owner) else { return true }
            self.saved(kept)
        }
        guard result.leavesCaptures else { return true }
        guard let kept = try await self.store.loadTranscript(id: id) else { return true }
        try Task.checkCancellation()
        let captures = await Task.detached(priority: .utility) {
            MeetingAudioCompactor.replacedCaptures(of: kept, in: directory, by: result.copies)
        }.value
        // A long call has thousands of files, and the window must not wait for all of them at once.
        for start in stride(from: 0, to: captures.count, by: self.capturesAtOnce) {
            try Task.checkCancellation()
            // A player or an export that took the old paths finishes first. No suspension from these checks
            // to the last file of the group: whoever opens the recording next finds the copies.
            guard self.isAllowed(), self.isFree(id), !MeetingAudioReading.isActive(id) else { return false }
            for url in captures[start..<min(start + self.capturesAtOnce, captures.count)] { try FileManager.default.removeItem(at: url) }
            await Task.yield()
        }
        return true
    }

    private func directory(of id: MeetingSessionID, owner: MeetingProfileOwnership?) async throws -> URL? {
        if let owner { return try await self.store.existingSessionDirectory(for: id, expectedOwnership: owner) }
        return try await self.store.existingSessionDirectory(for: id)
    }
}

/// Pichi: a recognition result is kept as text of up to hundreds of megabytes that nobody changes after it was
/// written, and it shrinks about twenty times. The file system does the compression, so every reader, the
/// recorded size and hash and earlier versions of the app see the same file.
nonisolated enum MeetingResultFileCompression {
    /// A smaller file saves less than the work costs. macOS leaves files over 512 MB as they are.
    static let sizes = 1_000_000...500_000_000

    static func compressResults(in directory: URL) async {
        #if os(macOS)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix("result-") && name.hasSuffix(".sidecar.json") {
            guard !Task.isCancelled else { return }
            let url = directory.appendingPathComponent(name)
            let work = Task.detached(priority: .utility) {
                do { _ = try self.compress(url) } catch is CancellationError {} catch {
                    DebugLogger.shared.warning("A result file stays uncompressed: errorCode=\(MeetingSessionFailure.diagnosticCode(for: error))", source: "MeetingResultFileCompression")
                }
            }
            await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        }
        #endif
    }

    #if os(macOS)
    static func isCompressed(_ url: URL) -> Bool {
        var status = stat()
        return lstat(url.path, &status) == 0 && status.st_flags & UInt32(UF_COMPRESSED) != 0
    }

    /// Replaces the file only by one with the same bytes. False when there was nothing to gain. A cancelled task ends
    /// the tool at once, because a deletion or the end of the app waits for this.
    static func compress(_ url: URL, tool: URL = URL(fileURLWithPath: "/usr/bin/ditto")) throws -> Bool {
        var status = stat()
        guard lstat(url.path, &status) == 0, status.st_mode & S_IFMT == S_IFREG, self.sizes.contains(Int(status.st_size)),
              status.st_flags & UInt32(UF_COMPRESSED) == 0 else { return false }
        let working = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).compress-tmp")
        try? FileManager.default.removeItem(at: working)
        defer { try? FileManager.default.removeItem(at: working) }
        let process = Process()
        process.executableURL = tool
        process.arguments = ["--noclone", "--hfsCompression", url.path, working.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        while process.isRunning {
            if Task.isCancelled { kill(process.processIdentifier, SIGKILL) }
            usleep(20_000)
        }
        try Task.checkCancellation()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
        guard self.isCompressed(working) else { return false }
        guard FileManager.default.contentsEqual(atPath: url.path, andPath: working.path) else { throw CocoaError(.fileReadCorruptFile) }
        try Task.checkCancellation()
        let handle = try FileHandle(forReadingFrom: working)
        defer { try? handle.close() }
        guard fcntl(handle.fileDescriptor, F_FULLFSYNC) == 0, rename(working.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        return true
    }
    #endif
}
