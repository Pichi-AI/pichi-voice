import CoreGraphics
import CoreMedia
import ScreenCaptureKit

nonisolated protocol MeetingVideoCaptureStream: AnyObject, Sendable {
    /// Begins to stop. Any thread, once. Whatever arrives later is ignored.
    func stop()
}

nonisolated enum MeetingVideoCaptureEvent: @unchecked Sendable {
    /// The system captures the source. A minimized window may send no picture for long after it.
    case started
    /// The time is on the host clock.
    case picture(CVPixelBuffer, capturedAt: CMTime)
    /// The capture has ended by itself. The code of the system's error.
    case failed(code: Int)
}

nonisolated enum MeetingVideoCapture {
    /// Returns before the capture runs: starting is slow, and so its errors come as events. Any thread may send events.
    typealias Open = @Sendable (MeetingVideoSource, @escaping @Sendable (MeetingVideoCaptureEvent) -> Void) throws -> any MeetingVideoCaptureStream

    static let pictureSize = CGSize(width: 1920, height: 1080)
    static let framesPerSecond = 5

    static let system = MeetingVideoSystemCapture.open(among: MeetingVideoSystemContent.all)

    /// Where a window or a monitor goes in the recorded picture: whole, undistorted, as large as fits, in the middle.
    /// Nil when nothing of it could be seen. Points or pixels give the same answer.
    static func placement(of source: CGSize, in picture: CGSize = Self.pictureSize) -> CGRect? {
        guard source.width > 0, source.height > 0, source.width.isFinite, source.height.isFinite else { return nil }
        let scale = min(picture.width / source.width, picture.height / source.height)
        // Color is stored once for every 2×2 pixels: an odd edge would mix with the background.
        let width = (source.width * scale / 2).rounded() * 2, height = (source.height * scale / 2).rounded() * 2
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

nonisolated struct MeetingVideoSystemWindow {
    let window: MeetingCallWindow
    let size: CGSize
    let makeStream: (SCStreamConfiguration, MeetingVideoSystemCapture) throws -> any MeetingVideoSystemStream
}

nonisolated struct MeetingVideoSystemDisplay {
    let displayID: UInt32
    let size: CGSize
    /// The windows of the given programs are left out, also those opened later.
    let makeStream: ([MeetingVideoSystemProgram], SCStreamConfiguration, MeetingVideoSystemCapture) throws -> any MeetingVideoSystemStream
}

nonisolated struct MeetingVideoSystemProgram: Equatable {
    let processID: Int32
    let bundleIdentifier: String
}

/// What the system can capture now.
nonisolated struct MeetingVideoSystemContent {
    typealias Find = @Sendable (@escaping @Sendable (Self, (any Error)?) -> Void) -> Void
    typealias Subject = (
        size: CGSize,
        isDisplay: Bool,
        area: CGRect?,
        makeStream: (SCStreamConfiguration, MeetingVideoSystemCapture) throws -> any MeetingVideoSystemStream
    )

    static let notificationCenter = "com.apple.notificationcenterui"

    var windows: [MeetingVideoSystemWindow] = []
    var displays: [MeetingVideoSystemDisplay] = []
    var programs: [MeetingVideoSystemProgram] = []

    /// Minimized windows too: their capture starts at once and sends pictures when they are back.
    static let all: Find = { reply in
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: false) { content, error in
            reply(content.map(Self.init) ?? .init(), error)
        }
    }

    func subject(of source: MeetingVideoSource) -> Subject? {
        switch source {
        case let .window(window):
            return self.windows.first { $0.window.isSameWindow(as: window) }.map { ($0.size, false, nil, $0.makeStream) }
        case let .page(page):
            // In a window of another size the area would show something else.
            return self.windows.first {
                $0.window.isSameWindow(as: page.window)
                    && abs($0.size.width - page.windowSize.width) <= 1 && abs($0.size.height - page.windowSize.height) <= 1
            }.map { ($0.size, false, page.area, $0.makeStream) }
        case let .display(display):
            let isOfCall = { (program: MeetingVideoSystemProgram) in
                program.processID == display.callProcessID || program.bundleIdentifier == display.callBundleIdentifier
            }
            guard let found = self.displays.first(where: { $0.displayID == display.displayID }),
                  self.programs.contains(where: isOfCall) else { return nil }
            let hidden = self.programs.filter { display.hidesCall && isOfCall($0) || $0.bundleIdentifier == Self.notificationCenter }
            return (found.size, true, nil, { try found.makeStream(hidden, $0, $1) })
        }
    }
}

private nonisolated extension MeetingVideoSystemContent {
    init(_ content: SCShareableContent) {
        self.init(
            windows: content.windows.compactMap(MeetingVideoSystemWindow.init),
            displays: content.displays.map { .init($0, among: content.applications) },
            programs: content.applications.map(MeetingVideoSystemProgram.init)
        )
    }
}

private nonisolated extension MeetingVideoSystemProgram {
    init(_ application: SCRunningApplication) {
        self.init(processID: application.processID, bundleIdentifier: application.bundleIdentifier)
    }
}

private nonisolated extension MeetingVideoSystemWindow {
    init?(_ window: SCWindow) {
        guard let owner = window.owningApplication else { return nil }
        self.init(
            window: .init(windowID: window.windowID, processID: owner.processID, bundleIdentifier: owner.bundleIdentifier),
            size: window.frame.size
        ) { configuration, capture in
            try capture.makeSystemStream(SCContentFilter(desktopIndependentWindow: window), configuration)
        }
    }
}

private nonisolated extension MeetingVideoSystemDisplay {
    init(_ display: SCDisplay, among applications: [SCRunningApplication]) {
        self.init(displayID: display.displayID, size: display.frame.size) { hidden, configuration, capture in
            let excluded = applications.filter { hidden.contains(.init($0)) }
            return try capture.makeSystemStream(
                SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: []),
                configuration
            )
        }
    }
}

private nonisolated extension MeetingVideoSystemCapture {
    func makeSystemStream(_ filter: SCContentFilter, _ configuration: SCStreamConfiguration) throws -> SCStream {
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.queue)
        return stream
    }
}

/// One capture of one window or monitor. It never moves on to another: when this one is gone, the capture has failed.
final nonisolated class MeetingVideoSystemCapture: NSObject, MeetingVideoCaptureStream, @unchecked Sendable {
    let queue = DispatchQueue(label: "ai.pichi.voice.meeting-video-capture", qos: .utility)
    private let report: @Sendable (MeetingVideoCaptureEvent) -> Void
    private let lock = NSLock()
    private var stream: (any MeetingVideoSystemStream)?
    private var isRunning = false
    private var isOver = false
    private var place = CGRect(origin: .zero, size: MeetingVideoCapture.pictureSize)
    private var isDisplay = false
    private var area: CGRect?

    private init(report: @escaping @Sendable (MeetingVideoCaptureEvent) -> Void) { self.report = report }

    static func open(among findContent: @escaping MeetingVideoSystemContent.Find, longestStart: Double = 10) -> MeetingVideoCapture.Open {
        { source, report in
            let capture = MeetingVideoSystemCapture(report: report)
            findContent { content, error in capture.start(content.subject(of: source), error) }
            // The system leaves a request without any answer when its capture service is interrupted.
            capture.queue.asyncAfter(deadline: .now() + longestStart) { [weak capture] in capture?.giveUpStarting() }
            return capture
        }
    }

    static func configuration(place: CGRect, isDisplay: Bool, area: CGRect? = nil) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.width = Int(MeetingVideoCapture.pictureSize.width)
        configuration.height = Int(MeetingVideoCapture.pictureSize.height)
        if let area { configuration.sourceRect = area }
        configuration.destinationRect = place
        configuration.scalesToFit = true
        configuration.preservesAspectRatio = true
        configuration.captureResolution = .best
        configuration.ignoreShadowsSingleWindow = true
        // Otherwise the part of the window beyond the edge of the screen is black.
        configuration.ignoreGlobalClipSingleWindow = true
        configuration.backgroundColor = .black
        configuration.showsCursor = isDisplay
        configuration.includeChildWindows = isDisplay
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        // The curve that players expect. With the one of `itur_709` they show the picture too light.
        configuration.colorSpaceName = CGColorSpace.coreMedia709
        configuration.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(MeetingVideoCapture.framesPerSecond))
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

    private func start(_ found: MeetingVideoSystemContent.Subject?, _ error: (any Error)?) {
        guard !self.lock.withLock({ self.isOver }) else { return }
        guard let found else { return self.fail(error ?? SCStreamError(.noCaptureSource)) }
        do {
            self.place = MeetingVideoCapture.placement(of: found.area?.size ?? found.size) ?? self.place
            self.isDisplay = found.isDisplay
            self.area = found.area
            let stream = try found.makeStream(Self.configuration(place: self.place, isDisplay: self.isDisplay, area: self.area), self)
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
        // A page keeps its area. When its window changes, the page is checked and captured anew.
        if self.area == nil, let bounds = info[.contentRect] as? NSDictionary, let rect = CGRect(dictionaryRepresentation: bounds) { self.follow(rect.size) }
        self.report(.picture(picture, capturedAt: sample.presentationTimeStamp))
    }

    /// The system fits a source that has changed into the old place: whole and undistorted, but small or aside.
    private func follow(_ size: CGSize) {
        // A new place changes the reported size by a fraction, and rounding must not ask for another place forever.
        guard let place = MeetingVideoCapture.placement(of: size),
              abs(place.width - self.place.width) > 2 || abs(place.height - self.place.height) > 2,
              let stream = self.lock.withLock({ self.isRunning ? self.stream : nil }) else { return }
        self.place = place
        stream.updateConfiguration(Self.configuration(place: place, isDisplay: self.isDisplay), completionHandler: nil)
    }
}

nonisolated extension MeetingVideoSystemCapture: SCStreamOutput, SCStreamDelegate {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) { self.receive(sampleBuffer) }
    func stream(_ stream: SCStream, didStopWithError error: any Error) { self.fail(error) }
}
