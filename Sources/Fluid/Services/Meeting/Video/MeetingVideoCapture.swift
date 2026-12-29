import CoreGraphics
import CoreMedia
import ScreenCaptureKit

nonisolated protocol MeetingVideoCaptureStream: AnyObject, Sendable {
    /// Begins to stop. Any thread, once. Whatever arrives later is ignored.
    func stop()
}

nonisolated enum MeetingVideoCaptureEvent: @unchecked Sendable {
    /// The system captures the window. A minimized one may send no picture for long after it.
    case started
    /// The time is on the host clock.
    case picture(CVPixelBuffer, capturedAt: CMTime)
    /// The capture has ended by itself. The code of the system's error.
    case failed(code: Int)
}

nonisolated enum MeetingVideoCapture {
    /// Returns before the capture runs: starting is slow, and so its errors come as events. Any thread may send events.
    typealias Open = @Sendable (MeetingVideoWindow, @escaping @Sendable (MeetingVideoCaptureEvent) -> Void) throws -> any MeetingVideoCaptureStream

    /// The sound's capture does not come back after these either.
    static func finalAbsence(code: Int) -> MeetingVideoAbsence? {
        switch SCStreamError.Code(rawValue: code) {
        case .userStopped: .stoppedInSystem
        case .userDeclined: .screenAccessDenied
        default: nil
        }
    }

    static let system = MeetingVideoSystemCapture.open(among: MeetingVideoSystemWindow.all)

    /// Where a window goes in the recorded picture: whole, undistorted, as large as fits, in the middle.
    /// Nil when nothing of it could be seen. Points or pixels give the same answer.
    static func placement(of window: CGSize, in picture: CGSize = MeetingVideoEncoder.pictureSize) -> CGRect? {
        guard window.width > 0, window.height > 0, window.width.isFinite, window.height.isFinite else { return nil }
        let scale = min(picture.width / window.width, picture.height / window.height)
        // Color is stored once for every 2×2 pixels: an odd edge would mix with the background.
        let width = (window.width * scale / 2).rounded() * 2, height = (window.height * scale / 2).rounded() * 2
        guard width > 0, height > 0 else { return nil }
        return CGRect(
            x: ((picture.width - width) / 4).rounded(.down) * 2,
            y: ((picture.height - height) / 4).rounded(.down) * 2,
            width: width,
            height: height
        )
    }
}

/// What this code needs of `SCStream`. Tests put another one here.
nonisolated protocol MeetingVideoSystemStream: AnyObject {
    func startCapture(completionHandler: (@Sendable ((any Error)?) -> Void)?)
    func updateConfiguration(_ configuration: SCStreamConfiguration, completionHandler: (@Sendable ((any Error)?) -> Void)?)
    func stopCapture(completionHandler: (@Sendable ((any Error)?) -> Void)?)
}

nonisolated extension SCStream: MeetingVideoSystemStream {}

/// A window that the system can capture.
nonisolated struct MeetingVideoSystemWindow {
    typealias Find = @Sendable (@escaping @Sendable ([Self], (any Error)?) -> Void) -> Void

    let window: MeetingVideoWindow
    let size: CGSize
    let makeStream: (SCStreamConfiguration, MeetingVideoSystemCapture) throws -> any MeetingVideoSystemStream

    /// Minimized windows too: their capture starts at once and sends pictures when they are back.
    static let all: Find = { reply in
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: false) { content, error in
            reply(content?.windows.compactMap(Self.init) ?? [], error)
        }
    }
}

private nonisolated extension MeetingVideoSystemWindow {
    init?(_ window: SCWindow) {
        guard let owner = window.owningApplication else { return nil }
        self.init(
            window: .init(windowID: window.windowID, processID: owner.processID, bundleIdentifier: owner.bundleIdentifier),
            size: window.frame.size
        ) { configuration, capture in
            let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: configuration, delegate: capture)
            try stream.addStreamOutput(capture, type: .screen, sampleHandlerQueue: capture.queue)
            return stream
        }
    }
}

/// One capture of one window. It never moves on to another window: when this one is gone, the capture has failed.
final nonisolated class MeetingVideoSystemCapture: NSObject, MeetingVideoCaptureStream, @unchecked Sendable {
    let queue = DispatchQueue(label: "ai.pichi.voice.meeting-video-capture", qos: .utility)
    private let report: @Sendable (MeetingVideoCaptureEvent) -> Void
    private let lock = NSLock()
    private var stream: (any MeetingVideoSystemStream)?
    private var isRunning = false
    private var isOver = false
    private var place = CGRect(origin: .zero, size: MeetingVideoEncoder.pictureSize)

    private init(report: @escaping @Sendable (MeetingVideoCaptureEvent) -> Void) { self.report = report }

    static func open(among findWindows: @escaping MeetingVideoSystemWindow.Find, longestStart: Double = 10) -> MeetingVideoCapture.Open {
        { window, report in
            let capture = MeetingVideoSystemCapture(report: report)
            findWindows { windows, error in capture.start(windows.first { $0.window.isSameWindow(as: window) }, error) }
            // The system leaves a request without any answer when its capture service is interrupted.
            capture.queue.asyncAfter(deadline: .now() + longestStart) { [weak capture] in capture?.giveUpStarting() }
            return capture
        }
    }

    static func configuration(place: CGRect) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.width = Int(MeetingVideoEncoder.pictureSize.width)
        configuration.height = Int(MeetingVideoEncoder.pictureSize.height)
        configuration.destinationRect = place
        configuration.scalesToFit = true
        configuration.preservesAspectRatio = true
        configuration.captureResolution = .best
        configuration.ignoreShadowsSingleWindow = true
        // Otherwise the part of the window beyond the edge of the screen is black.
        configuration.ignoreGlobalClipSingleWindow = true
        configuration.backgroundColor = .black
        configuration.showsCursor = false
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        // The curve that players expect. With the one of `itur_709` they show the picture too light.
        configuration.colorSpaceName = CGColorSpace.coreMedia709
        configuration.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(MeetingVideoEncoder.framesPerSecond))
        // The documented maximum. While all of them are in use the capture waits, and then sends the window as it is.
        configuration.queueDepth = 8
        return configuration
    }

    /// The system refuses to stop a stream that is still starting, and then starts it. `didStart` stops that one.
    func stop() {
        let running = self.lock.withLock {
            defer { self.stream = nil }
            self.isOver = true
            return self.isRunning ? self.stream : nil
        }
        if let running { Self.stop(running) }
    }

    private static func stop(_ stream: any MeetingVideoSystemStream) {
        stream.stopCapture { _ in withExtendedLifetime(stream) {} }
    }

    private func start(_ found: MeetingVideoSystemWindow?, _ error: (any Error)?) {
        guard !self.lock.withLock({ self.isOver }) else { return }
        guard let found else { return self.fail(error ?? SCStreamError(.noCaptureSource)) }
        do {
            self.place = MeetingVideoCapture.placement(of: found.size) ?? self.place
            let stream = try found.makeStream(Self.configuration(place: self.place), self)
            let isWanted = self.lock.withLock {
                if !self.isOver { self.stream = stream }
                return !self.isOver
            }
            guard isWanted else { return }
            stream.startCapture { error in self.didStart(stream, error) }
        } catch {
            self.fail(error)
        }
    }

    private func didStart(_ stream: any MeetingVideoSystemStream, _ error: (any Error)?) {
        if let error { return self.fail(error) }
        let isWanted = self.lock.withLock {
            self.isRunning = !self.isOver
            return !self.isOver
        }
        if isWanted { self.report(.started) } else { Self.stop(stream) }
    }

    func giveUpStarting() {
        if !self.lock.withLock({ self.isRunning }) { self.fail(SCStreamError(.failedToStart)) }
    }

    func fail(_ error: any Error) {
        let isNew = self.lock.withLock {
            defer {
                self.isOver = true
                self.stream = nil
            }
            return !self.isOver
        }
        if isNew { self.report(.failed(code: (error as NSError).code)) }
    }

    func receive(_ sample: CMSampleBuffer) {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first, info[.status] as? Int == SCFrameStatus.complete.rawValue,
              let picture = sample.imageBuffer, sample.presentationTimeStamp.isNumeric,
              !self.lock.withLock({ self.isOver }) else { return }
        if let bounds = info[.contentRect] as? NSDictionary, let rect = CGRect(dictionaryRepresentation: bounds) { self.follow(rect.size) }
        self.report(.picture(picture, capturedAt: sample.presentationTimeStamp))
    }

    /// The system fits a window that has changed into the old place: whole and undistorted, but small or aside.
    private func follow(_ size: CGSize) {
        // A new place changes the reported size by a fraction, and rounding must not ask for another place forever.
        guard let place = MeetingVideoCapture.placement(of: size),
              abs(place.width - self.place.width) > 2 || abs(place.height - self.place.height) > 2,
              let stream = self.lock.withLock({ self.isRunning ? self.stream : nil }) else { return }
        self.place = place
        stream.updateConfiguration(Self.configuration(place: place), completionHandler: nil)
    }
}

nonisolated extension MeetingVideoSystemCapture: SCStreamOutput, SCStreamDelegate {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) { self.receive(sampleBuffer) }
    func stream(_ stream: SCStream, didStopWithError error: any Error) { self.fail(error) }
}
