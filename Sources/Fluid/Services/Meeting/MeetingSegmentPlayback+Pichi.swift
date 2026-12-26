@preconcurrency import AVFoundation
import Foundation

/// What the player is given to play.
nonisolated struct MeetingPlaybackSound: @unchecked Sendable {
    let composition: AVMutableComposition
    let stretches: [MeetingSegmentPlaybackPlan.Stretch]
    /// The recorded tracks in the composition. A track without any sound is not among them.
    var tracks: [UUID: CMPersistentTrackID] = [:]
    var mix: AVAudioMix?
    /// Where the recording ends.
    var end = 0.0
}

extension MeetingSegmentPlayback {
    /// A paragraph by itself, as its one track has it.
    nonisolated static func paragraph(of session: MeetingSession, segment: MeetingTranscriptSegment, directory: URL) async throws -> MeetingPlaybackSound {
        let (composition, stretches) = try await self.composition(session: session, segment: segment, directory: directory, skippingUnreadable: false)
        return MeetingPlaybackSound(composition: composition, stretches: stretches)
    }

    /// Everything that was recorded, all voices together and each in its time, as the exported file has them.
    nonisolated static func wholeRecording(of session: MeetingSession, directory: URL) async throws -> MeetingPlaybackSound {
        guard MeetingAudioExporter.isAvailable(session) else { throw MeetingSegmentPlaybackError.unavailable }
        let tracks = MeetingAudioExporter.audibleTracks(of: session)
        let segments = try tracks.map { try MeetingSegmentPlaybackPlan.wholeTrack($0.id, of: session) }
        let end = segments.map(\.end.seconds).max() ?? 0
        if segments.count == 1 {
            let (composition, stretches) = try await self.composition(session: session, segment: segments[0], directory: directory, skippingUnreadable: true)
            let output = try await composition.loadTracks(withMediaType: .audio).first
            return MeetingPlaybackSound(composition: composition, stretches: stretches,
                                        tracks: output.map { [tracks[0].id: $0.trackID] } ?? [:], end: end)
        }
        // Sidecar verification and path resolution are disk work, outside the main actor.
        let plans = try await MeetingSegmentPlaybackPlan.prepare {
            let manifest = try MeetingSegmentPlaybackPlan.manifest(of: session, in: directory)
            return try segments.map { segment in
                try Task.checkCancellation()
                let slices: [MeetingSegmentPlaybackPlan.Slice]
                do {
                    slices = try MeetingSegmentPlaybackPlan.slices(
                        session: session,
                        segment: segment,
                        manifest: manifest,
                        directory: directory,
                        skippingUnreadable: true
                    )
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // One unavailable voice does not exclude the other.
                    slices = []
                }
                return (id: segment.sourceTrackID, slices: slices)
            }
        }
        let sounds = try await self.sounds(of: plans.flatMap(\.slices).map(\.source), skippingUnreadable: true)
        let voices = plans.map { (id: $0.id, slices: $0.slices.filter { sounds[$0.source] != nil }) }.filter { !$0.slices.isEmpty }
        let stretches = MeetingSegmentPlaybackPlan.stretches(of: voices.map(\.slices))
        guard !stretches.isEmpty else { throw MeetingSegmentPlaybackError.unavailable }
        let composition = AVMutableComposition()
        var outputs: [UUID: CMPersistentTrackID] = [:]
        for voice in voices {
            guard let output = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw MeetingSegmentPlaybackError.unavailable }
            var previousEnd = CMTime.zero, formats: [MeetingSegmentPlaybackPlan.Source: (soundEnd: CMTime, scale: CMTimeScale)] = [:]
            for slice in MeetingSegmentPlaybackPlan.joined(voice.slices) {
                try Task.checkCancellation()
                guard let sound = sounds[slice.source] else { continue }
                do {
                    if formats[slice.source] == nil {
                        let (range, scale) = try await sound.track.load(.timeRange, .naturalTimeScale)
                        formats[slice.source] = (range.end, scale)
                    }
                    guard let format = formats[slice.source] else { continue }
                    let start = MeetingSegmentPlaybackPlan.elapsed(at: slice.position, inMerged: stretches)
                    let source = CMTimeRange(start: MeetingAudioExporter.time(slice.start, format.scale), end: MeetingAudioExporter.time(slice.end, format.scale))
                    try MeetingAudioExporter.insert(source, of: sound.track, into: output, start: MeetingAudioExporter.time(start, format.scale),
                                                    end: MeetingAudioExporter.time(start + slice.duration, format.scale),
                                                    soundEnd: format.soundEnd, previousEnd: &previousEnd)
                } catch {
                    guard !Task.isCancelled else { throw error }
                }
            }
            if previousEnd > .zero { outputs[voice.id] = output.trackID } else { composition.removeTrack(output) }
        }
        guard !outputs.isEmpty else { throw MeetingSegmentPlaybackError.unavailable }
        return MeetingPlaybackSound(composition: composition, stretches: stretches, tracks: outputs,
                                    mix: MeetingAudioExporter.mix(of: composition.tracks), end: end)
    }
}

nonisolated extension MeetingSegmentPlaybackPlan {
    /// Two pieces closer than this play as one.
    private static let joint = 0.001

    /// Whether a whole recording can be played from a paragraph. Without that the paragraph plays by itself.
    static func hasWholeRecording(_ session: MeetingSession, with trackID: UUID) -> Bool {
        MeetingAudioExporter.isAvailable(session) && MeetingAudioExporter.audibleTracks(of: session).contains {
            $0.id == trackID && (session.resultSidecarReference != nil || session.timebase.recordingTimePolicy == .hostMonotonicV1 || self.hasSteadyClock($0))
        }
    }

    /// Where a player finds the sound: the file, the track in it and the second at which it begins there.
    static func source(of sound: MeetingStoredSound, in directory: URL) throws -> (Source, first: Double) {
        let url = try MeetingChunkPathConfinement.containedURL(sessionDirectory: directory, relativePath: sound.path)
        let place = try sound.place(at: url)
        return (Source(url: url, track: place.track.map(CMPersistentTrackID.init)), place.second)
    }

    static func hasSteadyClock(_ track: MeetingAudioTrack) -> Bool {
        track.clockDrift == nil && track.captureEras?.contains(where: { $0.clockDrift != nil }) != true
    }

    /// The player asks thirty times a second. Between two paragraph boundaries the answer stays the same
    /// unless the listener chooses a different voice. Replacing the text replaces this timeline with it.
    struct Timeline {
        let places: [Place]
        private var previous: (id: MeetingTranscriptSegmentID, from: Double, until: Double)?

        init(_ places: [Place]) { self.places = places }

        mutating func place(at position: Double, keeping current: MeetingTranscriptSegmentID?) -> MeetingTranscriptSegmentID? {
            if let previous, current == previous.id, position >= previous.from, position < previous.until { return previous.id }
            guard let id = MeetingSegmentPlaybackPlan.place(at: position, in: self.places, keeping: current) else { return nil }
            // Another voice can start or end out of text order. A seek before this interval also needs a fresh lookup.
            var until = Double.infinity
            for place in self.places {
                if place.start > position { until = min(until, place.start) }
                if let end = place.end, end > position { until = min(until, end) }
            }
            self.previous = (id, position, until)
            return id
        }
    }

    /// The paragraph being said. While two people speak at once it stays with the one it was with. In a silence it stays
    /// with the last voice heard.
    static func place(at position: Double, in places: [Place], keeping current: MeetingTranscriptSegmentID?) -> MeetingTranscriptSegmentID? {
        let isSaid = { (place: Place) in place.start <= position && place.end.map { position < $0 } == true }
        if let current, let place = places.first(where: { $0.segmentID == current }), isSaid(place) { return current }
        if let said = places.last(where: isSaid) { return said.segmentID }
        let begun = places.lazy.filter { $0.start <= position }
        // Without ends the last one to begin goes on.
        return (begun.last { $0.end == nil } ?? begun.max { ($0.end ?? 0) < ($1.end ?? 0) } ?? places.first)?.segmentID
    }

    /// Capture checks the clock several times a second. Sound stays in one piece while it is less than a sample off, and
    /// a piece that begins before the last one ended begins where that ended.
    static func joined(_ slices: [Slice]) -> [Slice] {
        let sample = 1.0 / 48_000
        return slices.sorted { $0.position < $1.position }.reduce(into: []) { joined, slice in
            guard let last = joined.last else { return joined.append(slice) }
            let isNext = last.source == slice.source && abs(slice.start - last.end) < sample
                && abs((slice.position + slice.duration - last.position) - (slice.end - last.start)) < sample
            if isNext {
                joined[joined.count - 1] = Slice(source: last.source, start: last.start, end: slice.end, position: last.position,
                                                 duration: slice.position + slice.duration - last.position)
                return
            }
            let late = max(0, last.position + last.duration - slice.position)
            guard late > self.joint else { return joined.append(slice) }
            guard late < slice.duration, slice.start + late < slice.end else { return }
            joined.append(Slice(source: slice.source, start: slice.start + late, end: slice.end, position: slice.position + late, duration: slice.duration - late))
        }
    }

    /// Only for the union returned by stretches(of:). Its ends increase even when speakers
    /// overlap. Single-track pieces can have out-of-order ends and keep their first-match rule.
    static func elapsed(at position: Double, inMerged stretches: [Stretch]) -> Double {
        var low = 0, high = stretches.count
        while low < high {
            let mid = low + (high - low) / 2
            if position < stretches[mid].position + stretches[mid].duration { high = mid } else { low = mid + 1 }
        }
        guard low < stretches.count else { return stretches.last.map { $0.elapsed + $0.duration } ?? 0 }
        let piece = stretches[low]
        return piece.elapsed + max(0, position - piece.position)
    }

    /// The time in which any voice has sound. What plays leaves out only the time without a sound in all of them.
    static func stretches(of voices: [[Slice]]) -> [Stretch] {
        voices.joined().sorted { $0.position < $1.position }.reduce(into: []) { stretches, slice in
            let end = slice.position + slice.duration
            guard let last = stretches.last, slice.position <= last.position + last.duration + self.joint else {
                return stretches.append(Stretch(position: slice.position, elapsed: stretches.last.map { $0.elapsed + $0.duration } ?? 0, duration: slice.duration))
            }
            guard end > last.position + last.duration else { return }
            stretches[stretches.count - 1] = Stretch(position: last.position, elapsed: last.elapsed, duration: end - last.position)
        }
    }
}
