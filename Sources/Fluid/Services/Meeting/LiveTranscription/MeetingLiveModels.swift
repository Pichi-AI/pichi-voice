import AVFoundation
import CoreMedia
import Foundation

/// Internal live-only source tags: `.you` is the microphone track and `.them` is application audio.
/// Protected streaming results can additionally supply participant presentation without
/// changing source routing or partial recognition contracts.
nonisolated enum MeetingLiveSpeaker: Equatable {
    case you
    case them
}

nonisolated enum MeetingLiveAvailability: Equatable {
    case unavailable(reason: String)
    case degraded(reason: String)
    case available
}

nonisolated struct MeetingLiveUtterance: Identifiable, Equatable {
    var id: UUID
    var speaker: MeetingLiveSpeaker
    var text: String
    /// Session-relative seconds, derived from capture PTS — never from arrival order.
    var start: TimeInterval
    var end: TimeInterval
    /// A contextual privacy preview can expose only part of this finalized turn.
    /// Its original end then cannot retire the audio still waiting for safe text.
    var hasIncompleteTextCoverage = false
    /// Optional product speaker evidence for protected streaming results. Source-only engines
    /// and provisional hypotheses do not claim a participant identity.
    var participant: MeetingSpeakerPresentation? = nil
}

/// `id` is minted at the turn's first partial and reused as the `MeetingLiveUtterance.id` at EOU,
/// so SwiftUI keeps one continuous row identity as the bubble "solidifies".
nonisolated struct MeetingLivePartial: Equatable, Identifiable {
    var id: UUID
    var text: String
    var start: TimeInterval
    /// Upper capture bound for actually visible speech. Nil when publication cannot
    /// safely map its text prefix back to a complete audio fragment.
    var end: TimeInterval? = nil
    /// Whole-word prefix repeated in consecutive observations of this same turn.
    /// This is recognition evidence, not permission to publish unredacted text.
    var stableUTF16Count: Int? = nil
    /// Set by privacy projection when a visible prefix contains a real replacement mask.
    var containsPrivacyReplacement = false
    /// Recognition reached the end of a stopped recording, also when nothing new was said there.
    var endsRecording = false
}

/// Batch recognizers revise a growing audio prefix. Only words repeated across
/// observations are eligible for contextual privacy inference before the turn ends.
nonisolated enum MeetingSpeechHypothesisStability {
    static func stableUTF16Count(previous: String, current: String) -> Int {
        guard previous.utf16.count <= 32_768, current.utf16.count <= 32_768 else { return 0 }
        let common = String(zip(previous, current).prefix { $0.0 == $0.1 }.map(\.0))
        var boundary = common.startIndex
        for index in common.indices where common[index].isWhitespace {
            boundary = common.index(after: index)
        }
        // A repeated sentence terminator closes its preceding word. An open last
        // token remains tentative even if two short hypotheses happened to match.
        if let last = common.last, ".!?…".contains(last) { boundary = common.endIndex }
        return common[..<boundary].utf16.count
    }
}

/// In-memory only. Never written into `MeetingSession.transcriptSegments`, so it can never reach
/// the manifest, Copy Transcript, or Export — those all read a `MeetingSession` value, a type this
/// struct cannot become.
nonisolated struct MeetingLiveTranscriptSnapshot: Equatable {
    private static let finalizedTurnIDCap = 64

    /// Assigned under the coordinator's state lock, independently of callback delivery order.
    var revision: UInt64 = 0
    var utterances: [MeetingLiveUtterance] = []
    var partials: [MeetingLiveSpeaker: MeetingLivePartial] = [:]
    var availability: MeetingLiveAvailability = .unavailable(reason: "Live captions have not started.")
    /// Turn IDs whose EOU already fired — a partial for one of these is a stale, out-of-order
    /// arrival that must not resurrect a bubble. Oldest-first so eviction trims from the front.
    private(set) var finalizedTurnIDs: [UUID] = []
    /// After Stop: every recorded word is in this text. Corrections and speakers can still follow.
    var endsRecording = false

    static let empty = MeetingLiveTranscriptSnapshot()

    var hasText: Bool { !self.utterances.isEmpty || !self.partials.isEmpty }

    /// Old callbacks must neither roll back this session nor repopulate a stopped/new session.
    func accepts(_ update: Self, generation: UUID, activeGeneration: UUID?) -> Bool {
        generation == activeGeneration && update.revision > self.revision
    }

    /// Inserts keeping `utterances` sorted by `start` — two engines finalize independently, so a
    /// later-arriving utterance with an earlier PTS must still land in the right place.
    func inserting(_ utterance: MeetingLiveUtterance) -> MeetingLiveTranscriptSnapshot {
        var copy = self
        let index = copy.utterances.firstIndex { $0.start > utterance.start } ?? copy.utterances.count
        copy.utterances.insert(utterance, at: index)
        copy.markFinalized(utterance.id)
        return copy
    }

    /// Replaces, never appends — and drops a partial whose turn already finalized.
    func settingPartial(_ partial: MeetingLivePartial?, for speaker: MeetingLiveSpeaker) -> MeetingLiveTranscriptSnapshot {
        var copy = self
        if var partial, !partial.text.isEmpty {
            guard !copy.finalizedTurnIDs.contains(partial.id) else { return copy }
            if partial.stableUTF16Count == nil, let previous = copy.partials[speaker], previous.id == partial.id {
                partial.stableUTF16Count = MeetingSpeechHypothesisStability.stableUTF16Count(
                    previous: previous.text, current: partial.text)
            }
            copy.partials[speaker] = partial
        } else {
            copy.partials.removeValue(forKey: speaker)
        }
        return copy
    }

    /// Finalizes a turn without an utterance — the echo-suppression path, where the bubble is
    /// discarded rather than solidified.
    func markingFinalized(_ id: UUID) -> MeetingLiveTranscriptSnapshot {
        var copy = self
        copy.markFinalized(id)
        return copy
    }

    /// A checkpoint commits one source. An unrelated source's preview cannot restore
    /// the committing source's older hypothesis while the reading projection awaits.
    func preservingConcurrentPartials(from current: Self,
                                      since previous: [MeetingLiveSpeaker: MeetingLivePartial],
                                      committing source: MeetingLiveSpeaker?) -> Self {
        var result = self
        for key in [MeetingLiveSpeaker.you, .them] {
            if key != source || current.partials[key] != previous[key] {
                result.partials[key] = current.partials[key]
            }
        }
        return result
    }

    private mutating func markFinalized(_ id: UUID) {
        guard !self.finalizedTurnIDs.contains(id) else { return }
        self.finalizedTurnIDs.append(id)
        if self.finalizedTurnIDs.count > Self.finalizedTurnIDCap {
            self.finalizedTurnIDs.removeFirst(self.finalizedTurnIDs.count - Self.finalizedTurnIDCap)
        }
    }

    /// True when this snapshot holds words the earlier one did not: somebody is talking. A caption
    /// that only went away, or captions becoming available, is not speech.
    func hasNewWords(since earlier: MeetingLiveTranscriptSnapshot) -> Bool {
        // Participant refinement is presentation metadata, not additional speech. Keep the
        // common append/refinement path allocation-free even for a long live transcript.
        if self.utterances.count > earlier.utterances.count { return true }
        if self.utterances.count == earlier.utterances.count {
            if zip(self.utterances, earlier.utterances).contains(where: { $0.id != $1.id || $0.text != $1.text }) { return true }
        } else {
            let earlierText = Dictionary(earlier.utterances.map { ($0.id, $0.text) },
                                         uniquingKeysWith: { _, latest in latest })
            if self.utterances.contains(where: { earlierText[$0.id] != $0.text }) { return true }
        }
        return self.partials.contains { speaker, partial in earlier.partials[speaker]?.text != partial.text }
    }

    func settingAvailability(_ availability: MeetingLiveAvailability) -> MeetingLiveTranscriptSnapshot {
        var copy = self
        copy.availability = availability
        return copy
    }
}

/// Pure row composition for the live captions card: finalized turns in transcript order, then
/// active partials bottom-pinned by turn start, so a solidifying bubble keeps its row identity.
nonisolated enum MeetingLiveBubbleComposer {
    nonisolated struct Row: Identifiable, Equatable {
        var id: UUID
        var speaker: MeetingLiveSpeaker
        var text: String
        var isPartial: Bool
        var showsLabel: Bool
        var participant: MeetingSpeakerPresentation? = nil
        /// Original session-relative first-word time, retained independently of reading ownership.
        var start: TimeInterval = 0
        /// The first word of the current readable participant turn, including layout continuations.
        var readingTurnStart: TimeInterval = 0

        var hasReadableParticipant: Bool {
            self.participant?.hasReadableParticipant == true
        }

        func hasSameSpeaker(as other: Self) -> Bool {
            self.speaker == other.speaker && self.participant?.identity == other.participant?.identity
        }
    }

    static func rowsForDisplay(_ snapshot: MeetingLiveTranscriptSnapshot) async throws -> [Row] {
        let work = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let rows = Self.rows(for: snapshot)
            try Task.checkCancellation()
            return rows
        }
        return try await withTaskCancellationHandler {
            let result = try await work.value
            try Task.checkCancellation()
            return result
        } onCancel: { work.cancel() }
    }

    static func rows(for snapshot: MeetingLiveTranscriptSnapshot) -> [Row] {
        var rows = snapshot.utterances.map {
            Row(id: $0.id, speaker: $0.speaker, text: $0.text, isPartial: false,
                showsLabel: false, participant: $0.participant, start: $0.start)
        }
        let activePartials = [MeetingLiveSpeaker.you, .them]
            .compactMap { speaker in snapshot.partials[speaker].map { (speaker, $0) } }
            .filter { pair in !snapshot.utterances.contains { $0.id == pair.1.id } }
            .sorted { $0.1.start < $1.1.start }
        for (speaker, partial) in activePartials {
            rows.append(Row(id: partial.id, speaker: speaker, text: partial.text, isPartial: true,
                            showsLabel: false, start: partial.start))
        }

        // A capture source can contain several voices. Only explicit participant evidence
        // continues a readable turn; unresolved words and source-only hypotheses cannot
        // borrow the previous participant's identity.
        var readingTurns: [MeetingLiveSpeaker: (participant: MeetingSpeakerPresentation, start: TimeInterval)] = [:]
        for index in rows.indices {
            let source = rows[index].speaker
            let previous = readingTurns[source]
            if rows[index].hasReadableParticipant, let participant = rows[index].participant {
                let start = previous.flatMap { $0.participant.identity == participant.identity ? $0.start : nil }
                    ?? rows[index].start
                readingTurns[source] = (participant, start)
                rows[index].readingTurnStart = start
            } else {
                readingTurns.removeValue(forKey: source)
                rows[index].readingTurnStart = rows[index].start
            }
        }

        var labelIndex = rows.startIndex
        for index in rows.indices {
            // A source header is useful before participant identification is available.
            rows[index].showsLabel = index == rows.startIndex || !rows[index].hasSameSpeaker(as: rows[index - 1])
            if rows[index].showsLabel { labelIndex = index }
            // The visible header belongs to the complete continuous reading turn, even
            // when long text is divided into several layout paragraphs below that header.
            if rows[index].participant?.isEstimated == true {
                rows[labelIndex].participant = rows[labelIndex].participant?.markingEstimated()
            }
        }
        return rows
    }
}

nonisolated enum MeetingLiveTimeConversion {
    /// Mirrors the batch pipeline: session time is capture PTS relative to the capture origin,
    /// clamped at zero. Never derived from converted-sample counts or wall-clock arrival time.
    static func sessionSeconds(pts: CMTime, origin: CMTime) -> TimeInterval {
        guard pts.isValid, pts.isNumeric, origin.isValid, origin.isNumeric else { return 0 }
        return max(0, CMTimeGetSeconds(pts - origin))
    }
}

/// Thread-safe, set-once-per-session capture origin shared by both source tracks so their
/// timestamps land on the same clock.
final nonisolated class MeetingLiveOriginBox: @unchecked Sendable {
    private let lock = NSLock()
    private var origin: CMTime?
    private var frozen = false

    /// A recording's master origin never follows a later packet or a restarted producer.
    @discardableResult
    func freeze(_ pts: CMTime) -> CMTime {
        self.lock.withLock {
            if self.frozen, let origin { return origin }
            self.origin = pts
            self.frozen = true
            return pts
        }
    }

    @discardableResult
    func establish(_ pts: CMTime) -> CMTime {
        self.lock.lock()
        defer { self.lock.unlock() }
        if let existing = self.origin {
            if self.frozen { return existing }
            let earliest = min(pts, existing)
            self.origin = earliest
            return earliest
        }
        self.origin = pts
        return pts
    }

    var current: CMTime? {
        self.lock.lock()
        defer { self.lock.unlock() }
        return self.origin
    }
}

/// Echo suppression: on speakers, the far end bleeds into the microphone track. This is text-only
/// (the offline signal scorer needs data live capture can't produce), comparing a mic utterance
/// against recently finalized application-audio text.
nonisolated enum MeetingLiveEchoFilter {
    static func recentThemText(
        from themUtterances: [MeetingLiveUtterance],
        before cutoff: TimeInterval,
        windowSeconds: TimeInterval
    ) -> String {
        themUtterances
            .filter { $0.end > cutoff - windowSeconds && $0.start < cutoff }
            .sorted { $0.start < $1.start }
            .map(\.text)
            .joined(separator: " ")
    }

    static func shouldSuppress(micText: String, recentThemText: String) -> Bool {
        guard !recentThemText.isEmpty else { return false }
        return MeetingEchoDetector.isLikelyEcho(micText: micText, remoteText: recentThemText)
    }
}

/// Copies PCM data out of a `CMSampleBuffer` immediately so nothing captured on the capture queue
/// outlives this call. Never throws into the capture callback — invalid buffers are simply dropped.
nonisolated enum MeetingLiveSampleCopy {
    struct Sample: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
        let pts: CMTime
        let duration: CMTime
        var clockPacket: MeetingCaptureClockMetadata.Packet? = nil
    }

    static func copy(_ sampleBuffer: CMSampleBuffer) -> Sample? {
        guard CMSampleBufferIsValid(sampleBuffer), CMSampleBufferDataIsReady(sampleBuffer) else { return nil }
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
              let sourceFormat = try? MeetingPCMFormatResolver.resolve(formatDescription)
        else { return nil }

        let frameCount = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: sourceFormat, frameCapacity: frameCount)
        else { return nil }
        buffer.frameLength = frameCount

        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: 0,
            frameCount: Int32(frameCount),
            into: buffer.mutableAudioBufferList
        )
        guard status == noErr else { return nil }

        let copiedBuffer: AVAudioPCMBuffer
        if sourceFormat.channelCount > 2,
           MeetingPCMFormatContract.layoutData(formatDescription) == nil
        {
            guard let mono = self.downmixLayoutlessMultichannel(buffer) else { return nil }
            copiedBuffer = mono
        } else {
            copiedBuffer = buffer
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid, pts.isNumeric else { return nil }

        var duration = CMSampleBufferGetDuration(sampleBuffer)
        let clockPacket = MeetingCaptureClockMetadata.read(from: sampleBuffer)
        if let first = clockPacket?.mapping.spans.first, let last = clockPacket?.mapping.spans.last {
            duration = CMTime(seconds: last.hostEnd.seconds - first.hostStart.seconds, preferredTimescale: 1_000_000_000)
        } else if !duration.isValid || !duration.isNumeric || duration <= .zero {
            duration = CMTime(value: CMTimeValue(frameCount), timescale: CMTimeScale(copiedBuffer.format.sampleRate.rounded()))
        }
        return Sample(buffer: copiedBuffer, pts: pts, duration: duration,
                      clockPacket: clockPacket)
    }

    private static func downmixLayoutlessMultichannel(_ source: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let channelCount = Int(source.format.channelCount)
        guard channelCount > 1,
              source.format.commonFormat == .pcmFormatFloat32,
              let monoFormat = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: source.format.sampleRate,
                  channels: 1,
                  interleaved: false
              ),
              let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: source.frameLength),
              let destination = mono.floatChannelData?[0]
        else { return nil }

        let frameCount = Int(source.frameLength)
        let buffers = UnsafeMutableAudioBufferListPointer(source.mutableAudioBufferList)
        if source.format.isInterleaved {
            guard buffers.count == 1,
                  buffers[0].mNumberChannels == source.format.channelCount,
                  let data = buffers[0].mData?.assumingMemoryBound(to: Float.self)
            else { return nil }
            for frame in 0..<frameCount {
                var sum: Double = 0
                let offset = frame * channelCount
                for channel in 0..<channelCount {
                    sum += Double(data[offset + channel])
                }
                destination[frame] = Float(sum / Double(channelCount))
            }
        } else {
            guard buffers.count == channelCount,
                  buffers.allSatisfy({ $0.mNumberChannels == 1 && $0.mData != nil })
            else { return nil }
            let channelData = buffers.compactMap { $0.mData?.assumingMemoryBound(to: Float.self) }
            guard channelData.count == channelCount else { return nil }
            for frame in 0..<frameCount {
                var sum: Double = 0
                for channel in 0..<channelCount {
                    sum += Double(channelData[channel][frame])
                }
                destination[frame] = Float(sum / Double(channelCount))
            }
        }
        mono.frameLength = source.frameLength
        return mono
    }
}
