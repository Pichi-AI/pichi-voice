@preconcurrency import AVFoundation
import Foundation

/// One portable AAC mix, optionally with a completed window capture. Platforms own destination selection and presentation.
nonisolated enum MeetingAudioExporter {
    private static let publicationLock = NSLock()

    static func export(
        of session: MeetingSession, from sourceDirectory: URL, into destinationFolder: URL,
        window: (timing: RecordingShareMovie, source: URL)? = nil,
        copyItem: @escaping @Sendable (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) },
        validatePublication: @escaping @Sendable () throws -> Void = {}
    ) async throws -> URL {
        try Task.checkCancellation()
        guard self.isAvailable(session) else { throw CocoaError(.fileNoSuchFile) }
        // Immutable source snapshot; synchronous disk work and encoding stay off the UI actor.
        let worker = Task.detached(priority: .utility) {
            let accessing = destinationFolder.startAccessingSecurityScopedResource()
            defer { if accessing { destinationFolder.stopAccessingSecurityScopedResource() } }
            return try await stageExport(
                of: session,
                from: sourceDirectory,
                into: destinationFolder,
                window: window,
                copyItem: copyItem,
                validatePublication: validatePublication
            )
        }
        // A synchronous copy may not be interruptible. Always join worker retirement and cleanup.
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: { worker.cancel() }
    }

    /// Whether the sound may be taken out of this meeting at all, for a file or for listening.
    static func isAvailable(_ session: MeetingSession) -> Bool {
        !session.isLocalContentConcealed && session.retention.audioDeletedAt == nil && session.hasFinalizedAudio
    }

    /// The microphone and the sound of the call are recorded apart and belong together.
    static func audibleTracks(of session: MeetingSession) -> [MeetingAudioTrack] {
        session.audioTracks.filter { $0.chunks.contains { $0.finalizationState == .finalized && $0.byteCount > 0 } }
    }

    /// The sound a chunk is played from: a file, or its place in the recording's one file.
    static func sound(of chunk: MeetingAudioChunk, hostClock: Bool) -> MeetingStoredSound? {
        let path = hostClock ? chunk.compactAudio?.relativeFilePath ?? chunk.captureAnalysisAsset?.relativeFilePath
            : MeetingAudioPresentation.relativePlaybackPath(for: chunk)
        let stored = chunk.storedSound
        return path.map { $0 == stored.path ? stored : MeetingStoredSound(path: $0, byteCount: 0, sha256: "") }
    }

    /// Leaves headroom when microphone and system audio speak together.
    static func mix(of tracks: [AVAssetTrack]) -> AVAudioMix {
        let mix = AVMutableAudioMix()
        mix.inputParameters = tracks.map {
            let parameters = AVMutableAudioMixInputParameters(track: $0)
            parameters.setVolume(1 / Float(tracks.count), at: .zero)
            return parameters
        }
        return mix
    }

    private static func stageExport(
        of session: MeetingSession, from sourceDirectory: URL, into destinationFolder: URL,
        window: (timing: RecordingShareMovie, source: URL)?,
        copyItem: (URL, URL) throws -> Void,
        validatePublication: () throws -> Void
    ) async throws -> URL {
        try Task.checkCancellation()
        let manager = FileManager.default
        let staging = destinationFolder.appendingPathComponent(".\(UUID().uuidString).export-tmp", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: staging) }
        let origin = MeetingAnalysisManifest.presentationOrigin(of: session)
        let encoded = staging.appendingPathComponent(window == nil ? "audio.m4a" : "video.mp4")
        let isCopied = try window == nil && MeetingRecordingCopy.write(session, from: sourceDirectory, origin: origin, to: encoded)
        let composition = AVMutableComposition()
        if !isCopied {
            try await compose(audibleTracks(of: session), from: sourceDirectory, into: composition, origin: origin,
                              useHostClock: session.timebase.recordingTimePolicy == .hostMonotonicV1,
                              staging: staging, copyItem: copyItem)
        }
        let mix = mix(of: composition.tracks)
        if let window {
            try validatePublication()
            try await window.timing.export(movie: window.source, composition: composition, mix: mix, to: encoded)
        } else if !isCopied {
            guard let encoder = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A) else {
                throw CocoaError(.fileWriteUnknown)
            }
            encoder.audioMix = mix
            encoder.shouldOptimizeForNetworkUse = true
            try Task.checkCancellation()
            // The native async API cancels its encoder and waits for the terminal callback.
            try await encoder.export(to: encoded, as: .m4a)
        }
        try Task.checkCancellation()
        try validatePublication()
        try Task.checkCancellation()
        // Only final publication is serialized. Concurrent encoders use distinct private staging.
        return try publicationLock.withLock {
            try validatePublication()
            try Task.checkCancellation()
            let baseName = sanitizedExportName(session.displayTitle)
            while true {
                let name = uniqueExportName(baseName, suffix: "." + encoded.pathExtension, in: destinationFolder, fileManager: manager)
                let destination = destinationFolder.appendingPathComponent(name)
                do {
                    // Successful move is the commit point. Late cancellation preserves output.
                    try manager.moveItem(at: encoded, to: destination)
                    return destination
                } catch CocoaError.fileWriteFileExists { try Task.checkCancellation() }
            }
        }
    }

    /// Screen captures own their closed source directory until finalization. Ordinary exports
    /// keep their private snapshot because the user may concurrently remove the meeting.
    static func compose(
        _ audioTracks: [MeetingAudioTrack], from sourceDirectory: URL, into composition: AVMutableComposition,
        origin: Double, useHostClock: Bool?, staging: URL?, copyItem: (URL, URL) throws -> Void
    ) async throws {
        guard origin.isFinite else { throw CocoaError(.fileReadCorruptFile) }
        var inserted = false, copies: [URL: URL] = [:]
        for track in audioTracks {
            guard let output = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw CocoaError(.fileReadCorruptFile) }
            var previousEnd = CMTime.zero
            for chunk in track.chunks.sorted(by: { $0.presentationStart < $1.presentationStart })
                where chunk.finalizationState == .finalized && chunk.byteCount > 0 {
                try Task.checkCancellation()
                let hostClock = useHostClock ?? (chunk.clockMapping != nil)
                guard let sound = sound(of: chunk, hostClock: hostClock), chunk.presentationStart.timescale > 0, chunk.presentationEnd.timescale > 0,
                      chunk.presentationEnd > chunk.presentationStart else { throw CocoaError(.fileReadCorruptFile) }
                let source = try MeetingChunkPathConfinement.containedURL(sessionDirectory: sourceDirectory, relativePath: sound.path)
                let local = copies[source] ?? staging?.appendingPathComponent(UUID().uuidString).appendingPathExtension(source.pathExtension) ?? source
                // Retain a private snapshot so deletion cannot produce a successful partial export.
                if staging != nil, copies.updateValue(local, forKey: source) == nil { try copyItem(source, local) }
                try Task.checkCancellation()
                let asset = AVURLAsset(url: local)
                let tracks = try await withTaskCancellationHandler {
                    try await asset.loadTracks(withMediaType: .audio)
                } onCancel: { asset.cancelLoading() }
                let place = try sound.place(at: local)
                guard let input = tracks.first(where: { place.track == nil || $0.trackID == place.track.map(CMPersistentTrackID.init) })
                else { throw CocoaError(.fileReadCorruptFile) }
                var (available, scale) = try await input.load(.timeRange, .naturalTimeScale)
                if let part = sound.place {
                    available = available.intersection(.init(start: time(place.second, scale), duration: time(Double(part.frames.count) / Double(scale), scale)))
                }
                guard available.isValid, available.duration.isNumeric, available.duration > .zero else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                if hostClock {
                    let mapping = try MeetingHostClockMapping.validated(chunk: chunk)
                    let decoded = try sound.open(at: local)
                    guard let metadata = chunk.captureAnalysisAsset, let sampleRate = metadata.sampleRate,
                          decoded.length == mapping.frameCount, decoded.processingFormat.sampleRate == sampleRate,
                          Int(decoded.processingFormat.channelCount) == metadata.channelCount else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    for piece in pieces(of: mapping, sampleRate: sampleRate) {
                        let range = CMTimeRange(start: time(place.second + piece.frameStart / sampleRate, scale), end: time(place.second + piece.frameEnd / sampleRate, scale))
                        try insert(range, of: input, into: output, start: time(piece.hostStart.seconds - origin, scale),
                                   end: time(piece.hostEnd.seconds - origin, scale), soundEnd: available.end, previousEnd: &previousEnd)
                    }
                } else {
                    // Legacy sample-clock chunks have no persisted frame mapping. AVFoundation
                    // supplies the actual playable range, including the container's codec trim.
                    try insert(available, of: input, into: output, start: time(chunk.presentationStart.seconds - origin, scale),
                               end: time(chunk.presentationEnd.seconds - origin, scale), soundEnd: available.end, previousEnd: &previousEnd)
                }
                inserted = true
            }
        }
        guard inserted, composition.duration > .zero else { throw CocoaError(.fileNoSuchFile) }
    }

    /// Whole samples of the recorded file. The encoder drops tens of milliseconds at a joint that is off by a nanosecond.
    static func time(_ seconds: Double, _ scale: CMTimeScale) -> CMTime {
        guard seconds.isFinite, abs(seconds) < 1e9 else { return .invalid }
        return CMTime(value: CMTimeValue((seconds * Double(scale)).rounded()), timescale: scale)
    }

    /// Capture checks the clock several times a second. Sound stays in one piece while it is less than a sample off.
    private static func pieces(of mapping: MeetingAudioClockMapping, sampleRate: Double) -> [MeetingAudioClockSpan] {
        mapping.spans.reduce(into: []) { pieces, span in
            if let last = pieces.last, !span.discontinuityBefore,
               abs(span.hostEnd.seconds - last.hostStart.seconds - (span.frameEnd - last.frameStart) / sampleRate) * sampleRate < 1 {
                pieces[pieces.count - 1].frameEnd = span.frameEnd
                pieces[pieces.count - 1].hostEnd = span.hostEnd
            } else { pieces.append(span) }
        }
    }

    /// Never stretches sound to fit the clock, the encoder damages it. A sample too many is cut and a missing one is repeated:
    /// the system reader skips a pause of one or two samples, and everything after it would play early.
    static func insert(_ source: CMTimeRange, of input: AVAssetTrack, into output: AVMutableCompositionTrack,
                               start: CMTime, end: CMTime, soundEnd: CMTime, previousEnd: inout CMTime) throws {
        let quantization = CMTime(value: 1, timescale: 1000)
        let pause = CMTimeSubtract(start, previousEnd)
        // Inserting an overlapping chunk on the same track would shift the remaining timeline.
        // Permit timestamp quantization only; different tracks are mixed independently.
        guard pause.isNumeric, end.isNumeric, CMTimeAdd(pause, quantization) >= .zero else { throw CocoaError(.fileReadCorruptFile) }
        let target = pause < quantization ? previousEnd : start
        var duration = CMTimeConvertScale(CMTimeSubtract(end, target), timescale: start.timescale, method: .roundTowardZero)
        // Sound that was lost stays silent.
        if CMTimeSubtract(duration, source.duration) > quantization { duration = source.duration }
        duration = CMTimeMinimum(duration, CMTimeSubtract(soundEnd, source.start))
        guard duration > .zero else { return }
        try output.insertTimeRange(CMTimeRange(start: source.start, duration: duration), of: input, at: target)
        previousEnd = CMTimeAdd(target, duration)
    }

    static func sanitizedExportName(_ title: String) -> String {
        // Keep readable names in every supported language, while leaving room for
        // extensions, collision suffixes and the audio export staging suffix.
        let allowed = CharacterSet.letters.union(.decimalDigits).union(.nonBaseCharacters)
            .union(CharacterSet(charactersIn: " _.-"))
        var sanitized = ""
        var byteCount = 0
        for character in title.precomposedStringWithCanonicalMapping {
            let safe = character.unicodeScalars.allSatisfy { allowed.contains($0) } ? String(character) : "-"
            guard sanitized.count < 80, byteCount + safe.utf8.count <= 160 else { break }
            sanitized += safe
            byteCount += safe.utf8.count
        }
        // A path component must never become '.', '..' or a hidden file. The
        // allowlist above replaces slash, backslash, controls and bidi controls.
        sanitized = sanitized.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        return sanitized.isEmpty ? AppLocalization.text("Meeting") : sanitized
    }

    private static func uniqueExportName(_ baseName: String, suffix: String, in folder: URL, fileManager: FileManager) -> String {
        var candidate = baseName + suffix
        var number = 2
        while fileManager.fileExists(atPath: folder.appendingPathComponent(candidate).path) {
            candidate = "\(baseName) \(number)" + suffix
            number += 1
        }
        return candidate
    }

}
