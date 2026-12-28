import CoreMedia
import Foundation
import VideoToolbox

/// Compresses pictures into the frames of `MeetingVideoFile`.
///
/// The system's encoder exists from the first picture to `finish` or a failure; the next picture starts another one,
/// with a key frame. `encode` and `finish` belong to one queue, never the main one or the sound's.
final nonisolated class MeetingVideoEncoder: @unchecked Sendable {
    enum Failure: Error, Equatable {
        case cannotStart(OSStatus)
        case frameFailed(OSStatus)
    }

    /// The system's encoder. Tests put another one here to make it fail.
    protocol Session: AnyObject {
        /// `reply` comes once, later and on another thread. It has no sample when the encoder left the picture out.
        func encode(_ picture: CVPixelBuffer, at time: CMTime, isKey: Bool, reply: @escaping @Sendable (OSStatus, CMSampleBuffer?) -> Void) -> OSStatus
        /// Returns after all replies.
        func complete() -> OSStatus
        /// Waits for a running reply.
        func invalidate()
    }

    /// Called on the encoder's thread, one frame at a time and in order. While it waits, new pictures are left out.
    /// It may call `requestKeyFrame`, but `finish` and `cancel` would wait for it forever.
    typealias Output = @Sendable (Result<MeetingVideoFile.Frame, Failure>) -> Void

    static let pictureSize = CGSize(width: 1920, height: 1080)
    static let framesPerSecond = 5
    static let maximumPicturesInWork = 4

    private final class Run {
        let session: Session
        var picturesInWork = 0
        var isStarted = false
        var hasFailed = false
        var awaitsKeyFrame = false
        init(_ session: Session) { self.session = session }
    }

    private let makeSession: @Sendable () throws -> Session
    private let output: Output
    private let lock = NSLock()
    /// Held while `output` runs, so `cancel` can wait for it. Always taken before `lock`.
    private let delivery = NSLock()
    private var run: Run?
    private var wantsKeyFrame = false
    private var lastTime = CMTime.invalid
    private var isCancelled = false

    init(makeSession: @escaping @Sendable () throws -> Session = { try HardwareSession() }, output: @escaping Output) {
        self.makeSession = makeSession
        self.output = output
    }

    deinit {
        // The last reference can go away inside a reply, and invalidating waits for that reply.
        guard let session = self.run?.session else { return }
        nonisolated(unsafe) let abandoned = session
        DispatchQueue.global(qos: .utility).async { abandoned.invalidate() }
    }

    /// False when the picture was left out: too many are in work, its time is not later than the last one's, or all is cancelled.
    /// Errors come from here or, later, through `output`. Either way the next picture starts a new encoder.
    @discardableResult
    func encode(_ picture: CVPixelBuffer, at time: CMTime) throws -> Bool {
        let isLater = time.isNumeric && !(self.lock.withLock { self.lastTime.isValid && time <= self.lastTime })
        guard isLater, let run = try self.currentRun() else { return false }
        let isKey: Bool? = self.lock.withLock {
            guard self.run === run, !run.hasFailed, run.picturesInWork < Self.maximumPicturesInWork else { return nil }
            let isKey = self.wantsKeyFrame || !run.isStarted
            run.isStarted = true
            run.picturesInWork += 1
            if isKey { run.awaitsKeyFrame = true }
            self.wantsKeyFrame = false
            self.lastTime = time
            return isKey
        }
        guard let isKey else { return false }
        let status = run.session.encode(picture, at: time, isKey: isKey) { [weak self] status, sample in
            self?.receive(status, sample, isKey: isKey, from: run)
        }
        guard status != noErr else { return true }
        guard self.fail(run) else { return false }
        self.end(run)
        throw Failure.frameFailed(status)
    }

    /// The next picture becomes a key frame, unless one is already on its way.
    func requestKeyFrame() {
        self.lock.withLock {
            guard self.run?.awaitsKeyFrame != true else { return }
            self.wantsKeyFrame = true
        }
    }

    /// Returns when every picture taken so far has reached `output`, and lets the system's encoder go. For a pause and the end.
    func finish() throws {
        guard let run = self.lock.withLock({ self.run }) else { return }
        let status = run.session.complete()
        let hasFailed = status != noErr && self.fail(run)
        self.end(run)
        if hasFailed { throw Failure.frameFailed(status) }
    }

    /// Drops what is in work, for good. After it returns `output` is not called and is not running. Any thread.
    func cancel() {
        let run = self.lock.withLock {
            self.isCancelled = true
            return self.run
        }
        if let run { self.end(run) }
        self.delivery.withLock {}
    }

    private func currentRun() throws -> Run? {
        let (current, isCancelled) = self.lock.withLock { (self.run, self.isCancelled) }
        guard !isCancelled else { return nil }
        if let current {
            guard self.lock.withLock({ current.hasFailed }) else { return current }
            self.end(current)
        }
        let run = Run(try self.makeSession())
        let isWanted = self.lock.withLock {
            guard !self.isCancelled else { return false }
            self.run = run
            return true
        }
        guard isWanted else { run.session.invalidate(); return nil }
        return run
    }

    /// False when it is known already or nobody waits for the answers of this encoder any more.
    private func fail(_ run: Run) -> Bool {
        self.lock.withLock {
            guard self.run === run, !run.hasFailed else { return false }
            run.hasFailed = true
            return true
        }
    }

    private func end(_ run: Run) {
        self.lock.withLock { if self.run === run { self.run = nil } }
        run.session.invalidate()
    }

    private func receive(_ status: OSStatus, _ sample: CMSampleBuffer?, isKey: Bool, from run: Run) {
        self.delivery.withLock {
            let isCurrent = self.lock.withLock {
                guard self.run === run, !run.hasFailed else { return false }
                if isKey { run.awaitsKeyFrame = false }
                return true
            }
            guard isCurrent else { return }
            defer { self.lock.withLock { run.picturesInWork -= 1 } }
            do {
                guard status == noErr else { throw Failure.frameFailed(status) }
                if let frame = try Self.frame(sample) { self.output(.success(frame)) }
            } catch {
                guard self.fail(run) else { return }
                self.output(.failure(error as? Failure ?? .frameFailed(OSStatus(truncatingIfNeeded: (error as NSError).code))))
            }
        }
    }

    private static func frame(_ sample: CMSampleBuffer?) throws -> MeetingVideoFile.Frame? {
        guard let sample, let block = sample.dataBuffer, let format = sample.formatDescription else { return nil }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let isKey = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
        return .init(data: try block.dataBytes(), time: sample.presentationTimeStamp, isKey: isKey, format: format)
    }
}

extension MeetingVideoEncoder {
    final nonisolated class HardwareSession: Session {
        private static let bitRate = 200_000
        private static let properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_HEVC_Main_AutoLevel,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ExpectedFrameRate: MeetingVideoEncoder.framesPerSecond,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 60,
            kVTCompressionPropertyKey_AverageBitRate: bitRate,
            // The average alone is only a wish. Bytes and seconds: at most 1.5 times the average over 10 s.
            kVTCompressionPropertyKey_DataRateLimits: [bitRate / 8 * 15, 10],
            // One color space for the whole file: pictures that say they have another one are converted.
            kVTCompressionPropertyKey_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kVTCompressionPropertyKey_TransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2,
            kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
            // A picture of another size is not stretched.
            kVTCompressionPropertyKey_PixelTransferProperties: [kVTPixelTransferPropertyKey_ScalingMode: kVTScalingMode_Letterbox],
        ]

        private let session: VTCompressionSession

        init(requiresHardware: Bool = true) throws {
            var created: VTCompressionSession?
            let status = VTCompressionSessionCreate(
                allocator: nil,
                width: Int32(MeetingVideoEncoder.pictureSize.width),
                height: Int32(MeetingVideoEncoder.pictureSize.height),
                codecType: kCMVideoCodecType_HEVC,
                encoderSpecification: [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: requiresHardware] as CFDictionary,
                imageBufferAttributes: nil,
                compressedDataAllocator: nil,
                outputCallback: nil,
                refcon: nil,
                compressionSessionOut: &created
            )
            guard status == noErr, let created else { throw Failure.cannotStart(status) }
            self.session = created
            for (key, value) in Self.properties {
                let status = VTSessionSetProperty(created, key: key, value: value as CFTypeRef)
                // The software encoder has no hard limit of the rate.
                guard status == noErr || (status == kVTPropertyNotSupportedErr && !requiresHardware) else {
                    VTCompressionSessionInvalidate(created)
                    throw Failure.cannotStart(status)
                }
            }
        }

        func encode(_ picture: CVPixelBuffer, at time: CMTime, isKey: Bool, reply: @escaping @Sendable (OSStatus, CMSampleBuffer?) -> Void) -> OSStatus {
            VTCompressionSessionEncodeFrame(
                self.session,
                imageBuffer: picture,
                presentationTimeStamp: time,
                duration: .invalid,
                frameProperties: isKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil,
                infoFlagsOut: nil
            ) { status, _, sample in reply(status, sample) }
        }

        func complete() -> OSStatus { VTCompressionSessionCompleteFrames(self.session, untilPresentationTimeStamp: .invalid) }

        func invalidate() { VTCompressionSessionInvalidate(self.session) }
    }
}
