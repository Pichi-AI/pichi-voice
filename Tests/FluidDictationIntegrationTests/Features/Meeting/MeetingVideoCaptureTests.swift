@testable import FluidVoice_Debug
import ScreenCaptureKit
import XCTest

final class MeetingVideoCaptureTests: XCTestCase {
    func testWholeWindowIsAsLargeAsFitsInTheMiddle() {
        let expected: [(window: CGSize, place: CGRect)] = [
            (.init(width: 1920, height: 1080), .init(x: 0, y: 0, width: 1920, height: 1080)),
            (.init(width: 1402, height: 801), .init(x: 14, y: 0, width: 1890, height: 1080)),
            (.init(width: 1773, height: 801), .init(x: 0, y: 106, width: 1920, height: 868)),
            (.init(width: 2804, height: 1602), .init(x: 14, y: 0, width: 1890, height: 1080)),
            (.init(width: 3840, height: 2160), .init(x: 0, y: 0, width: 1920, height: 1080)),
            (.init(width: 192, height: 108), .init(x: 0, y: 0, width: 1920, height: 1080)),
            (.init(width: 400, height: 900), .init(x: 720, y: 0, width: 480, height: 1080)),
            (.init(width: 1600, height: 100), .init(x: 0, y: 480, width: 1920, height: 120)),
        ]
        for (window, place) in expected { XCTAssertEqual(MeetingVideoCapture.placement(of: window), place, "\(window)") }
    }

    func testEveryWindowStaysInsideWithEvenEdgesAndItsProportions() throws {
        for width in stride(from: 201.0, through: 3900, by: 37) {
            for height in stride(from: 151.0, through: 2300, by: 41) {
                let place = try XCTUnwrap(MeetingVideoCapture.placement(of: .init(width: width, height: height)))
                XCTAssertTrue(CGRect(origin: .zero, size: MeetingVideoCapture.pictureSize).contains(place), "\(width)×\(height)")
                XCTAssertTrue(place.width == 1920 || place.height == 1080, "\(width)×\(height)")
                for edge in [place.minX, place.minY, place.width, place.height] { XCTAssertEqual(edge.remainder(dividingBy: 2), 0, "\(width)×\(height)") }
                let scale = min(1920 / width, 1080 / height)
                XCTAssertEqual(place.width, width * scale, accuracy: 1.001, "\(width)×\(height)")
                XCTAssertEqual(place.height, height * scale, accuracy: 1.001, "\(width)×\(height)")
            }
        }
    }

    func testWindowWithNothingToShowHasNoPlace() {
        let empty: [CGSize] = [
            .zero, .init(width: 0, height: 800), .init(width: 800, height: 0), .init(width: -1402, height: 801), .init(width: 100_000, height: 1),
            .init(width: 1, height: 100_000), .init(width: CGFloat.nan, height: 801), .init(width: 1402, height: CGFloat.infinity),
        ]
        for window in empty { XCTAssertNil(MeetingVideoCapture.placement(of: window), "\(window)") }
    }

    func testOnlyTheGivenWindowOfItsOwnerIsCaptured() {
        let window = MeetingVideoWindowFixture.window
        let others = [
            MeetingCallWindow(windowID: 8, processID: window.processID, bundleIdentifier: window.bundleIdentifier),
            MeetingCallWindow(windowID: window.windowID, processID: 43, bundleIdentifier: window.bundleIdentifier),
        ]
        let missing = SystemCapture(windows: others)
        XCTAssertEqual(missing.events, ["failed -3815"])
        XCTAssertEqual(missing.system.opened, [])

        let found = SystemCapture(windows: others + [window])
        XCTAssertEqual(found.events, ["started"])
        XCTAssertEqual(found.system.opened, [window])
        XCTAssertEqual(found.system.starts, 1)
    }

    func testAWindowIsFoundWhateverItsBundleIdentifier() {
        let window = MeetingVideoWindowFixture.window
        for (listed, asked) in [("", window.bundleIdentifier), (window.bundleIdentifier, "")] {
            let found = MeetingCallWindow(windowID: window.windowID, processID: window.processID, bundleIdentifier: listed)
            let wanted = MeetingCallWindow(windowID: window.windowID, processID: window.processID, bundleIdentifier: asked)
            let capture = SystemCapture(of: .window(wanted), windows: [found])
            XCTAssertEqual(capture.events, ["started"])
            XCTAssertEqual(capture.system.opened, [found])
        }
    }

    func testWholeWindowIsAskedForWithoutSoundAndCursor() throws {
        let system = SystemCapture(size: .init(width: 1402, height: 801)).system
        let configuration = try XCTUnwrap(system.configurations.first)
        XCTAssertEqual(system.configurations.count, 1)
        XCTAssertEqual(configuration.width, 1920)
        XCTAssertEqual(configuration.height, 1080)
        XCTAssertEqual(configuration.destinationRect, .init(x: 14, y: 0, width: 1890, height: 1080))
        XCTAssertTrue(configuration.scalesToFit)
        XCTAssertTrue(configuration.preservesAspectRatio)
        XCTAssertTrue(configuration.ignoreGlobalClipSingleWindow)
        XCTAssertEqual(configuration.minimumFrameInterval, CMTime(value: 1, timescale: 5))
        XCTAssertEqual(configuration.pixelFormat, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        XCTAssertEqual(configuration.colorSpaceName, CGColorSpace.coreMedia709)
        XCTAssertEqual(configuration.colorMatrix, CGDisplayStream.yCbCrMatrix_ITU_R_709_2)
        XCTAssertLessThanOrEqual(configuration.queueDepth, 8)
        XCTAssertFalse(configuration.capturesAudio)
        XCTAssertFalse(configuration.captureMicrophone)
        XCTAssertFalse(configuration.showsCursor)
        XCTAssertFalse(configuration.includeChildWindows)
    }

    func testOnlyNewWholePicturesArrive() throws {
        let capture = SystemCapture()
        for status in [SCFrameStatus.idle, .blank, .suspended, .started, .stopped] { try capture.system.send(status: status, at: 1) }
        try capture.system.send(status: nil, at: 1)
        try capture.system.send(hasPicture: false, at: 1)
        try capture.system.send(at: .nan)
        XCTAssertEqual(capture.events, ["started"])
        let picture = try capture.system.send(at: 5000.25)
        XCTAssertEqual(capture.events, ["started", "picture 5000.25"])
        XCTAssertTrue(capture.log.lastPicture === picture)
    }

    func testRefusedStartIsReportedOnce() {
        let capture = SystemCapture(answersStart: false)
        XCTAssertEqual(capture.events, [])
        capture.system.answerStart(SCStreamError(.userDeclined))
        capture.system.end(SCStreamError(.internalError))
        capture.stream.stop()
        XCTAssertEqual(capture.events, ["failed -3801"])
        XCTAssertEqual(capture.system.stops, 0)
    }

    func testErrorsBeforeTheStreamAreReported() {
        XCTAssertEqual(SystemCapture(windows: [], findError: SCStreamError(.userDeclined)).events, ["failed -3801"])
        let refused = SystemCapture(makeError: SCStreamError(.invalidParameter))
        XCTAssertEqual(refused.events, ["failed -3812"])
        XCTAssertEqual(refused.system.starts, 0)
    }

    func testCaptureThatTheSystemEndsIsNotStoppedAgain() throws {
        let capture = SystemCapture()
        capture.system.end(SCStreamError(.userStopped))
        capture.system.end(SCStreamError(.internalError))
        try capture.system.send(at: 1)
        capture.stream.stop()
        XCTAssertEqual(capture.events, ["started", "failed -3817"])
        XCTAssertEqual(capture.system.stops, 0)
    }

    func testNothingArrivesAfterStop() throws {
        let capture = SystemCapture()
        try capture.system.send(at: 1)
        capture.stream.stop()
        try capture.system.send(size: .init(width: 700, height: 812), at: 2)
        capture.system.end(SCStreamError(.internalError))
        XCTAssertEqual(capture.events, ["started", "picture 1.0"])
        XCTAssertEqual(capture.system.stops, 1)
        XCTAssertEqual(capture.system.configurations.count, 1)
    }

    func testStopBeforeTheWindowIsFoundStartsNothing() {
        let capture = SystemCapture(answersFind: false)
        capture.stream.stop()
        capture.system.answerFind()
        XCTAssertEqual(capture.events, [])
        XCTAssertEqual(capture.system.opened, [])
    }

    /// The system refuses to stop a stream that is still starting.
    func testStopDuringTheStartStopsTheStreamOnceItRuns() throws {
        let capture = SystemCapture(answersStart: false)
        try capture.system.send(at: 1)
        capture.stream.stop()
        XCTAssertEqual(capture.system.stops, 0)
        try capture.system.send(at: 2)
        capture.system.answerStart(nil)
        XCTAssertEqual(capture.system.stops, 1)
        XCTAssertEqual(capture.events, ["picture 1.0"])

        let refused = SystemCapture(answersStart: false)
        refused.stream.stop()
        refused.system.answerStart(SCStreamError(.failedToStart))
        XCTAssertEqual(refused.system.stops, 0)
        XCTAssertEqual(refused.events, [])
    }

    func testStoppedCaptureIsLetGo() {
        for answersStart in [true, false] {
            var capture: SystemCapture? = SystemCapture(answersStart: answersStart)
            let system = capture?.system
            weak let stream = capture?.stream
            XCTAssertNotNil(stream)
            stream?.stop()
            capture = nil
            system?.answerStart(nil)
            XCTAssertEqual(system?.stops, 1)
            system?.letGoOfStreams()
            XCTAssertNil(stream, "answersStart=\(answersStart)")
        }
    }

    func testStartWithoutAnAnswerIsGivenUp() async throws {
        let ends = self.expectation(description: "given up")
        let silent = SystemCapture(answersFind: false, longestStart: 0) { if $0 == "failed -3802" { ends.fulfill() } }
        await self.fulfillment(of: [ends], timeout: 5)
        silent.system.answerFind()
        XCTAssertEqual(silent.system.opened, [])

        let late = SystemCapture(answersStart: false)
        try XCTUnwrap(late.stream as? MeetingVideoSystemCapture).giveUpStarting()
        late.system.answerStart(nil)
        XCTAssertEqual(late.events, ["failed -3802"])
        XCTAssertEqual(late.system.stops, 1)

        let running = SystemCapture()
        try XCTUnwrap(running.stream as? MeetingVideoSystemCapture).giveUpStarting()
        XCTAssertEqual(running.events, ["started"])
        XCTAssertEqual(running.system.stops, 0)
    }

    func testChangedWindowGetsItsOwnPlace() throws {
        let capture = SystemCapture(size: .init(width: 1000, height: 812), answersStart: false)
        try capture.system.send(size: .init(width: 700, height: 812), at: 1)
        XCTAssertEqual(capture.system.places, [.init(x: 294, y: 0, width: 1330, height: 1080)])
        capture.system.answerStart(nil)
        try capture.system.send(size: .init(width: 700, height: 812), at: 2)
        try capture.system.send(size: .init(width: 930.9, height: 1080), at: 3)
        try capture.system.send(size: .init(width: 700, height: 811), at: 4)
        try capture.system.send(size: .zero, at: 5)
        try capture.system.send(size: .init(width: 1500, height: 532), at: 6)
        try capture.system.send(size: .init(width: 1917.29, height: 680), at: 7)
        XCTAssertEqual(capture.system.places, [
            .init(x: 294, y: 0, width: 1330, height: 1080),
            .init(x: 494, y: 0, width: 932, height: 1080),
            .init(x: 0, y: 200, width: 1920, height: 680),
        ])
        XCTAssertEqual(capture.events.count, 8, "The picture that shows the change is not lost")
        for configuration in capture.system.configurations {
            XCTAssertEqual(configuration.width, 1920)
            XCTAssertEqual(configuration.pixelFormat, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
            XCTAssertFalse(configuration.includeChildWindows)
        }
    }

    // MARK: - A page

    func testOnlyTheAreaOfThePageIsCapturedAndKeepsItsPlace() throws {
        let page = MeetingVideoWindowFixture.placedPage
        let capture = SystemCapture(of: .page(page), windows: [page.window], size: page.windowSize)
        try capture.system.send(size: .init(width: 700, height: 812), at: 1)
        XCTAssertEqual(capture.events, ["started", "picture 1.0"])
        XCTAssertEqual(capture.system.opened, [page.window])
        let configuration = try XCTUnwrap(capture.system.configurations.first)
        XCTAssertEqual(capture.system.configurations.count, 1, "A window of another size is checked, not followed")
        XCTAssertEqual(configuration.sourceRect, page.area)
        XCTAssertEqual(configuration.destinationRect, MeetingVideoCapture.placement(of: page.area.size))
        XCTAssertEqual(configuration.width, 1920)
        XCTAssertEqual(configuration.height, 1080)
        XCTAssertFalse(configuration.showsCursor)
        XCTAssertFalse(configuration.includeChildWindows)
        XCTAssertEqual(SystemCapture().system.configurations.first?.sourceRect, .zero, "A window is whole")
    }

    func testAPageIsNotLookedForInAWindowOfAnotherSize() {
        let page = MeetingVideoWindowFixture.placedPage
        let sizes = [CGSize(width: page.windowSize.width, height: page.windowSize.height - 56), .init(width: 1920, height: 1080)]
        for size in sizes {
            let capture = SystemCapture(of: .page(page), windows: [page.window], size: size)
            XCTAssertEqual(capture.events, ["failed -3815"])
            XCTAssertEqual(capture.system.opened, [])
        }
    }

    // MARK: - A monitor

    func testOnlyTheCallProgramAndNotificationsAreLeftOutOfTheMonitor() {
        let call = MeetingVideoSystemProgram(processID: 42, bundleIdentifier: "")
        let callHelper = MeetingVideoSystemProgram(processID: 43, bundleIdentifier: MeetingVideoWindowFixture.calls)
        let notifications = MeetingVideoSystemProgram(processID: 50, bundleIdentifier: "com.apple.notificationcenterui")
        let others = [
            MeetingVideoSystemProgram(processID: ProcessInfo.processInfo.processIdentifier, bundleIdentifier: "ai.pichi.voice"),
            MeetingVideoSystemProgram(processID: 77, bundleIdentifier: MeetingVideoWindowFixture.other),
            MeetingVideoSystemProgram(processID: 78, bundleIdentifier: ""),
        ]
        let lists: [(programs: [MeetingVideoSystemProgram], hidden: [MeetingVideoSystemProgram])] = [
            ([call] + others + [callHelper, notifications], [call, callHelper, notifications]), (others + [call], [call]),
            (others + [callHelper], [callHelper]),
        ]
        for (programs, hidden) in lists {
            let capture = SystemCapture(of: MeetingVideoWindowFixture.display, displays: [2, 1], programs: programs)
            XCTAssertEqual(capture.events, ["started"])
            XCTAssertEqual(capture.system.openedDisplays, [1])
            XCTAssertEqual(capture.system.hidden, [hidden])
            XCTAssertEqual(capture.system.opened, [])
        }
        for programs in [[], others, others + [notifications]] {
            let capture = SystemCapture(of: MeetingVideoWindowFixture.display, displays: [2, 1], programs: programs)
            XCTAssertEqual(capture.events, ["failed -3815"])
            XCTAssertEqual(capture.system.openedDisplays, [])
            XCTAssertEqual(capture.system.opened, [])
        }
    }

    func testTheScreenSharedFromABrowserKeepsTheBrowserInThePicture() {
        let browser = MeetingVideoSystemProgram(processID: 70, bundleIdentifier: MeetingVideoWindowFixture.browser)
        let notifications = MeetingVideoSystemProgram(processID: 50, bundleIdentifier: "com.apple.notificationcenterui")
        let capture = SystemCapture(of: MeetingVideoWindowFixture.browserScreen, displays: [1], programs: [browser, notifications])
        XCTAssertEqual(capture.system.hidden, [[notifications]])
        XCTAssertEqual(SystemCapture(of: MeetingVideoWindowFixture.browserScreen, displays: [1]).events, ["failed -3815"], "The browser is gone")
    }

    func testTheWholeMonitorIsAskedForWithItsCursorAndPlacedOnce() throws {
        let capture = SystemCapture(of: MeetingVideoWindowFixture.display, displays: [1], size: .init(width: 1512, height: 982))
        let place = CGRect(x: 128, y: 0, width: 1662, height: 1080)
        for second in 1...5 { try capture.system.send(size: .init(width: 1662.9, height: 1080), at: Double(second)) }
        XCTAssertEqual(capture.system.places, [place])
        for second in 6...10 { try capture.system.send(size: .init(width: 1440, height: 1080), at: Double(second)) }
        XCTAssertEqual(capture.system.places, [place, .init(x: 240, y: 0, width: 1440, height: 1080)], "Another resolution of the monitor")
        for configuration in capture.system.configurations {
            XCTAssertTrue(configuration.showsCursor)
            XCTAssertTrue(configuration.includeChildWindows)
            XCTAssertEqual(configuration.width, 1920)
            XCTAssertEqual(configuration.height, 1080)
            XCTAssertEqual(configuration.minimumFrameInterval, CMTime(value: 1, timescale: 5))
            XCTAssertFalse(configuration.capturesAudio)
            XCTAssertFalse(configuration.captureMicrophone)
        }
    }

    func testAMonitorThatIsGoneIsNotReplacedByAnother() {
        let capture = SystemCapture(of: MeetingVideoWindowFixture.display, displays: [2])
        XCTAssertEqual(capture.events, ["failed -3815"])
        XCTAssertEqual(capture.system.openedDisplays, [])
        XCTAssertEqual(capture.system.opened, [])
    }
}

/// The real capture over a system in the test's hands.
private final class SystemCapture {
    let system: VideoTestSystem
    let log: VideoTestEvents
    let stream: any MeetingVideoCaptureStream
    var events: [String] { self.log.all }

    init(
        of source: MeetingVideoSource = .window(MeetingVideoWindowFixture.window),
        windows: [MeetingCallWindow] = [MeetingVideoWindowFixture.window],
        displays: [UInt32] = [],
        programs: [MeetingVideoSystemProgram] = [MeetingVideoWindowFixture.callProgram],
        size: CGSize = .init(width: 1920, height: 1080),
        findError: (any Error)? = nil,
        makeError: (any Error)? = nil,
        answersFind: Bool = true,
        answersStart: Bool = true,
        longestStart: Double = 600,
        onEvent: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        let system = VideoTestSystem(windows: windows, displays: displays, programs: programs, size: size), log = VideoTestEvents(onEvent: onEvent)
        system.findError = findError
        system.makeError = makeError
        system.answersFind = answersFind
        system.answersStart = answersStart
        self.system = system
        self.log = log
        do {
            self.stream = try MeetingVideoSystemCapture.open(among: system.find, longestStart: longestStart)(source, log.add)
        } catch {
            fatalError("Opening does not throw")
        }
    }
}

private final nonisolated class VideoTestEvents: @unchecked Sendable {
    private let lock = NSLock()
    private let onEvent: @Sendable (String) -> Void
    private var lines: [String] = []
    private var picture: CVPixelBuffer?
    init(onEvent: @escaping @Sendable (String) -> Void) { self.onEvent = onEvent }

    var all: [String] { self.lock.withLock { self.lines } }
    var lastPicture: CVPixelBuffer? { self.lock.withLock { self.picture } }
    var add: @Sendable (MeetingVideoCaptureEvent) -> Void {
        { event in
            let line = switch event {
            case .started: "started"
            case let .picture(_, time): "picture \(time.seconds)"
            case let .failed(code): "failed \(code)"
            }
            self.lock.withLock {
                self.lines.append(line)
                if case let .picture(picture, _) = event { self.picture = picture }
            }
            self.onEvent(line)
        }
    }
}

/// Answers instead of ScreenCaptureKit, on the thread that asks.
final nonisolated class VideoTestSystem: @unchecked Sendable {
    private typealias Reply = @Sendable ((any Error)?) -> Void

    private final class Stream: MeetingVideoSystemStream {
        private let system: VideoTestSystem
        /// The system's stream holds its output too.
        let output: MeetingVideoSystemCapture
        init(_ system: VideoTestSystem, _ output: MeetingVideoSystemCapture) {
            self.system = system
            self.output = output
        }

        func startCapture(completionHandler: (@Sendable ((any Error)?) -> Void)?) { self.system.start(completionHandler) }
        func updateConfiguration(_ configuration: SCStreamConfiguration, completionHandler: (@Sendable ((any Error)?) -> Void)?) {
            self.system.lock.withLock { self.system.asked.append(configuration) }
            completionHandler?(nil)
        }

        func stopCapture(completionHandler: (@Sendable ((any Error)?) -> Void)?) {
            self.system.lock.withLock { self.system.stopped += 1 }
            self.system.onStop()
            if self.system.answersStop { completionHandler?(nil) }
        }
    }

    private let lock = NSLock()
    private let size: CGSize
    private var known: [MeetingCallWindow]
    private var streams: [Stream] = []
    private var made: [MeetingCallWindow] = []
    private var knownDisplays: [UInt32]
    private var programs: [MeetingVideoSystemProgram]
    private var madeOfDisplays: [(displayID: UInt32, hidden: [MeetingVideoSystemProgram])] = []
    private var asked: [SCStreamConfiguration] = []
    private var started = 0
    private var stopped = 0
    private var waitingFind: (() -> Void)?
    private var waitingStart: Reply?

    var findError: (any Error)?
    var makeError: (any Error)?
    var answersFind = true
    var answersStart = true
    var answersStop = true
    var onStop: @Sendable () -> Void = {}

    init(
        windows: [MeetingCallWindow] = [],
        displays: [UInt32] = [],
        programs: [MeetingVideoSystemProgram] = [],
        size: CGSize = .init(width: 1920, height: 1080)
    ) {
        self.known = windows
        self.knownDisplays = displays
        self.programs = programs
        self.size = size
    }

    var opened: [MeetingCallWindow] { self.lock.withLock { self.made } }
    var openedDisplays: [UInt32] { self.lock.withLock { self.madeOfDisplays.map(\.displayID) } }
    var hidden: [[MeetingVideoSystemProgram]] { self.lock.withLock { self.madeOfDisplays.map(\.hidden) } }
    var configurations: [SCStreamConfiguration] { self.lock.withLock { self.asked } }
    var places: [CGRect] { self.configurations.map(\.destinationRect) }
    var starts: Int { self.lock.withLock { self.started } }
    var stops: Int { self.lock.withLock { self.stopped } }

    var find: MeetingVideoSystemContent.Find {
        { reply in
            let answer = { reply(self.content(), self.findError) }
            if self.answersFind { answer() } else { self.lock.withLock { self.waitingFind = answer } }
        }
    }

    func show(_ windows: [MeetingCallWindow]) { self.lock.withLock { self.known = windows } }
    func show(displays: [UInt32]) { self.lock.withLock { self.knownDisplays = displays } }

    private func content() -> MeetingVideoSystemContent {
        let (windows, displays, programs) = self.lock.withLock { (self.known, self.knownDisplays, self.programs) }
        return .init(windows: windows.map(self.window), displays: displays.map(self.display), programs: programs)
    }

    private func window(_ window: MeetingCallWindow) -> MeetingVideoSystemWindow {
        .init(window: window, size: self.size) { configuration, output in
            try self.makeStream(configuration, output) { self.made.append(window) }
        }
    }

    private func display(_ displayID: UInt32) -> MeetingVideoSystemDisplay {
        .init(displayID: displayID, size: self.size) { hidden, configuration, output in
            try self.makeStream(configuration, output) { self.madeOfDisplays.append((displayID, hidden)) }
        }
    }

    private func makeStream(_ configuration: SCStreamConfiguration, _ output: MeetingVideoSystemCapture, note: () -> Void) throws -> Stream {
        if let error = self.makeError { throw error }
        let stream = Stream(self, output)
        self.lock.withLock {
            note()
            self.asked.append(configuration)
            self.streams.append(stream)
        }
        return stream
    }

    private func start(_ reply: Reply?) {
        self.lock.withLock {
            self.started += 1
            self.waitingStart = reply
        }
        if self.answersStart { self.answerStart(nil) }
    }

    func answerFind() {
        let answer = self.lock.withLock {
            defer { self.waitingFind = nil }
            return self.waitingFind
        }
        answer?()
    }

    func answerStart(_ error: (any Error)?) {
        let reply = self.lock.withLock {
            defer { self.waitingStart = nil }
            return self.waitingStart
        }
        reply?(error)
    }

    func end(_ error: any Error) { self.lock.withLock { self.streams.last }?.output.fail(error) }
    func letGoOfStreams() { self.lock.withLock { self.streams = [] } }

    @discardableResult
    func send(
        _ color: VideoFrames.Color = (128, 128, 128),
        status: SCFrameStatus? = .complete,
        size: CGSize? = nil,
        hasPicture: Bool = true,
        at seconds: Double
    ) throws -> CVPixelBuffer? {
        let picture = hasPicture ? try VideoFrames.buffer(color, width: 1920, height: 1080) : nil
        let time = seconds.isNaN ? CMTime.invalid : CMTime(seconds: seconds, preferredTimescale: 1000)
        let sample = try Self.sample(picture, at: time)
        if let status {
            let all = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true)) as NSArray
            let info = try XCTUnwrap(all.firstObject as? NSMutableDictionary)
            info[SCStreamFrameInfo.status.rawValue] = status.rawValue
            if let size { info[SCStreamFrameInfo.contentRect.rawValue] = CGRect(origin: .zero, size: size).dictionaryRepresentation }
        }
        self.lock.withLock { self.streams.last }?.output.receive(sample)
        return picture
    }

    private static func sample(_ picture: CVPixelBuffer?, at time: CMTime) throws -> CMSampleBuffer {
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        if let picture {
            let format = try CMVideoFormatDescription(imageBuffer: picture)
            CMSampleBufferCreateReadyWithImageBuffer(
                allocator: nil,
                imageBuffer: picture,
                formatDescription: format,
                sampleTiming: &timing,
                sampleBufferOut: &sample
            )
        } else {
            CMSampleBufferCreateReady(
                allocator: nil,
                dataBuffer: nil,
                formatDescription: nil,
                sampleCount: 1,
                sampleTimingEntryCount: 1,
                sampleTimingArray: &timing,
                sampleSizeEntryCount: 0,
                sampleSizeArray: nil,
                sampleBufferOut: &sample
            )
        }
        return try XCTUnwrap(sample)
    }
}

nonisolated enum VideoFrames {
    typealias Color = (red: UInt8, green: UInt8, blue: UInt8)

    /// The BT.709 values of the color, saying that they are, as the system's capture does.
    static func buffer(_ color: Color, width: Int, height: Int) throws -> CVPixelBuffer {
        var created: CVPixelBuffer?
        let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        CVPixelBufferCreate(nil, width, height, format, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &created)
        let buffer = try XCTUnwrap(created)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let red = Double(color.red) / 255, green = Double(color.green) / 255, blue = Double(color.blue) / 255
        let luma = 0.2126 * red + 0.7152 * green + 0.0722 * blue
        let y = UInt8((16 + 219 * luma).rounded())
        let cb = UInt8((128 + 224 * (blue - luma) / 1.8556).rounded()), cr = UInt8((128 + 224 * (red - luma) / 1.5748).rounded())
        memset(CVPixelBufferGetBaseAddressOfPlane(buffer, 0), Int32(y), CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) * height)
        var pattern = [cb, cr, cb, cr]
        memset_pattern4(try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, 1)), &pattern, CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) * height / 2)
        for (key, value) in [
            (kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2),
            (kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2),
            (kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
        ] { CVBufferSetAttachment(buffer, key, value, .shouldPropagate) }
        return buffer
    }
}
