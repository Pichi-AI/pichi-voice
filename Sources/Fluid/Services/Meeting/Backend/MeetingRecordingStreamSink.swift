@preconcurrency import AVFoundation
import CoreMedia
import Foundation

nonisolated extension MeetingRecordingStream.Source {
    init(_ kind: MeetingAudioTrackKind) { self = kind == .microphone ? .microphone : .applicationAudio }
}

/// One chunk of a source inside the recording's one file. The chunk writer keeps its rules about order, time
/// and gaps; this only remembers which frames of the file belong to the chunk.
final nonisolated class MeetingRecordingStreamSink: MeetingAudioChunkSink, @unchecked Sendable {
    static let relativePath = "tracks/\(MeetingRecordingContainer.fileName)"

    private let stream: MeetingRecordingStream
    private let source: MeetingRecordingStream.Source
    private let voiceMask: MeetingVoiceMask?
    private var contract: MeetingPCMFormatContract?
    private var intent: MeetingAudioChunkLedgerIntent?
    private var stored: MeetingRecordingStream.Appended?
    private var isEnded = false
    private(set) var isUnusable = false

    init(stream: MeetingRecordingStream, kind: MeetingAudioTrackKind, voiceMask: MeetingVoiceMask? = nil) {
        self.stream = stream; self.source = .init(kind); self.voiceMask = voiceMask
    }

    var partialRelativeFilePath: String? { Self.relativePath }

    func begin(relativeFilePath: String, format: AVAudioFormat, contract: MeetingPCMFormatContract) throws {
        guard self.contract == nil else { throw MeetingPCMSinkError.alreadyBegun }
        guard relativeFilePath == Self.relativePath else { throw MeetingPCMSinkError.invalidRelativePath(relativeFilePath) }
        let asbd = format.streamDescription.pointee
        if self.voiceMask != nil, asbd.mSampleRate != 16_000 || asbd.mChannelsPerFrame != 1 {
            throw MeetingPCMSinkError.unsupportedClientFormat("Voice masking requires 16 kHz mono PCM.")
        }
        self.contract = contract
    }

    /// Written into the file at the chunk's first sound, so the file can be understood without its neighbours.
    func describe(_ intent: MeetingAudioChunkLedgerIntent) { self.intent = intent }

    func append(_ sampleBuffer: CMSampleBuffer) throws -> MeetingPCMAppendReceipt {
        guard let contract = self.contract else { throw MeetingPCMSinkError.notBegun }
        guard !self.isEnded else { throw MeetingPCMSinkError.alreadyFinalizedOrCancelled }
        guard CMSampleBufferIsValid(sampleBuffer), CMSampleBufferDataIsReady(sampleBuffer) else {
            throw MeetingPCMSinkError.invalidSampleBuffer("invalid or unready sample buffer")
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid, pts.isNumeric, pts.timescale > 0 else { throw MeetingPCMSinkError.invalidPresentationTime }
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee
        else { throw MeetingPCMSinkError.invalidSampleBuffer("missing audio format description") }
        let incoming: MeetingPCMFormatContract
        do { incoming = try MeetingPCMFormatContract(formatDescription: description) }
        catch { throw MeetingPCMSinkError.unsupportedClientFormat(error.localizedDescription) }
        guard incoming == contract else { throw MeetingPCMSinkError.formatMismatch(expected: contract.description, actual: incoming.description) }
        let frames = CMSampleBufferGetNumSamples(sampleBuffer), channels = Int(asbd.mChannelsPerFrame)
        guard frames > 0 else { throw MeetingPCMSinkError.invalidSampleBuffer("zero frames") }
        var packed = try MeetingAudioFilePCMChunkSink.AudioList(sampleBuffer: sampleBuffer)
            .interleavedFloat32(frames: frames, channels: channels, inputASBD: asbd)
        // Only this copy is changed, before anything of it is stored. Live recognition has its own.
        if let voiceMask { packed.withUnsafeMutableBytes { voiceMask.process($0.bindMemory(to: Float.self)) } }
        do {
            let added = try self.stream.append(packed, sampleRate: asbd.mSampleRate, channelCount: channels, source: self.source,
                                               startingPartAt: self.stored == nil ? pts.seconds : nil)
            if self.stored == nil { self.stored = added; self.markBeginning(added.firstFrame) }
            else { self.stored?.frameCount += added.frameCount }
        } catch let error as MeetingRecordingContainer.Failure { self.isUnusable = error.isLasting; throw MeetingPCMSinkError.underlyingFileError(String(describing: error)) }
        let duration = CMTime(seconds: Double(frames) / asbd.mSampleRate, preferredTimescale: 1_000_000_000)
        return .init(framesAccepted: Int64(frames), framesWritten: Int64(frames), presentationStart: pts, presentationDuration: duration)
    }

    private func markBeginning(_ frame: Int64) {
        guard let origin = self.stream.originSecond,
              let json = try? JSONEncoder().encode(MeetingRecordingPart(track: self.source.number, firstFrame: frame, origin: origin, intent: self.intent))
        else { return }
        try? self.stream.mark(json)
    }

    /// The end of the chunk and the frames it got. Its last packets reach the file with the sound that follows.
    func storedAsset() -> MeetingAudioAsset? {
        guard let stored = self.stored else { return nil }
        if !self.isEnded {
            self.isEnded = true
            self.stored?.frameCount += (try? self.stream.endPart(source: self.source)) ?? 0
        }
        return .init(role: .captureAnalysis, encoding: .aacLCRecordingV1, presence: .partial, relativeFilePath: Self.relativePath,
                     byteCount: 0, sampleRate: stored.sampleRate, channelCount: stored.channelCount,
                     frameCount: self.stored?.frameCount, recordingTrack: self.source.number, startFrame: stored.firstFrame)
    }

    func writeRecoveryMetadata(_ data: Data) throws { try self.stream.mark(data) }

    /// The journal verifies a chunk by its place in the file; this answers the same question for a caller of the protocol.
    func finalize() -> Result<MeetingPCMFinalization, MeetingPCMSinkError> {
        guard let asset = self.storedAsset(), let place = asset.recordingPlace else { return .failure(.notBegun) }
        do {
            let extent = try MeetingRecordingLibrary.extent(of: self.stream.url, track: place.track, frames: place.frames, syncing: true)
            return .success(.init(relativeFilePath: Self.relativePath, byteCount: extent.byteCount, sha256: extent.sha256,
                                  sampleRate: extent.sampleRate, channelCount: extent.channelCount, frameCount: Int64(place.frames.count)))
        } catch { return .failure(.finalizationVerificationFailed(String(describing: error))) }
    }

    /// Sound that was captured stays; there is no file of its own to take away.
    func cancel() { self.isEnded = true }
}
