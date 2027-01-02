@preconcurrency import AVFoundation
import CoreGraphics
import Darwin
import Foundation
import os
@preconcurrency import ScreenCaptureKit

nonisolated protocol MeetingWindowVideoSource: Sendable {
    func start(_ input: MeetingWindowVideoInput, quality: MeetingVideoQuality) async throws -> MeetingVideoEncoding
    /// Opens the same window anew. A still page sends its picture only once, and that one may belong to the hold.
    func restart(_ input: MeetingWindowVideoInput) async throws
    /// Throws `waiting` while the chosen window is there but shows something else.
    func verify() throws
    /// The user confirmed that the chosen window may be recorded with what it shows now.
    func acceptCurrentTitle()
    func stop() async
}

/// A single-slot mailbox. A busy encoder can shed a picture but never postpone Stop
/// behind a queue of IOSurfaces. The first terminal event closes admission synchronously.
final nonisolated class MeetingWindowVideoInput: @unchecked Sendable {
    typealias Status = MeetingWindowMovie.Status
    struct Frame: @unchecked Sendable {
        enum Admission: Sendable { case unchecked, allowed, held }
        let pixels: CVPixelBuffer?
        let time: CMTime
        let admission: Admission
    }
    private let lock = NSLock()
    let log: MeetingWindowVideoLog?
    init(log: MeetingWindowVideoLog? = nil) { self.log = log }

    private var terminal: (Status, CMTime)?
    private var pending: Frame?
    private var checkingPicture = false
    private var changes: UInt64 = 0
    private var titleAccepted: (@Sendable () -> Void)?
    private let wake = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    var frames: AsyncCompactMapSequence<AsyncStream<Void>, Frame> {
        wake.stream.compactMap { [self] in
            lock.withLock {
                defer { pending = nil }
                return pending
            }
        }
    }
    var end: (Status, CMTime)? { lock.withLock { terminal } }
    var holdRevision: UInt64 { lock.withLock { changes } }
    var hasPendingPicture: Bool { lock.withLock { checkingPicture || pending?.pixels != nil } }

    /// Inspect on the video callback queue, before another tab can replace the picture
    /// while the writer is suspended. Never call the window server under the mailbox lock.
    func offer(_ pixels: CVPixelBuffer?, at time: CMTime, from source: (any MeetingWindowVideoSource)? = nil,
               isCurrent: () -> Bool = { true }) {
        guard time.isNumeric else { return }
        var admission = Frame.Admission.unchecked
        if let source, pixels != nil {
            do {
                try source.verify()
                admission = .allowed
            } catch Status.waiting {
                admission = .held
            } catch {
                if isCurrent() { stop(error as? Status ?? .unavailable, at: time) }
                return
            }
        }
        guard isCurrent() else { return }
        if admission == .allowed { log?.resumed() }
        self.enqueue(pixels, at: time, admission: admission)
    }

    /// A title can change twice between pictures. This event must evict even a pending slide.
    func hold(at time: CMTime) {
        self.enqueue(nil, at: time, admission: .held)
    }

    /// A repeat must not advance the movie beyond a still slide that has not
    /// left the title check yet. The last approved slide is still valid.
    func beganCheckingPicture() {
        lock.withLock {
            guard terminal == nil else { return }
            checkingPicture = true
            if pending?.admission == .unchecked, pending?.pixels == nil { pending = nil }
        }
    }

    /// The pictures in question were dropped, so the last one may be repeated again.
    func stoppedCheckingPicture() { lock.withLock { checkingPicture = false } }

    private func enqueue(_ pixels: CVPixelBuffer?, at time: CMTime, admission: Frame.Admission) {
        lock.withLock {
            // An idle screen may never send this slide again. A timer can
            // refresh a previous tick, but only a real frame can replace pixels.
            guard terminal == nil else { return }
            if admission == .held || pixels != nil {
                checkingPicture = false
            } else if checkingPicture || pending?.pixels != nil {
                return
            }
            let shouldWake = pending == nil
            // This edge survives replacement of the pending frame, including by a timer.
            if admission == .held { changes &+= 1 }
            pending = Frame(pixels: admission == .held ? nil : pixels, time: time, admission: admission)
            if shouldWake { wake.continuation.yield(()) }
        }
    }

    /// The title is read at the click, so the user accepts what they see and nothing that comes later.
    func acceptCurrentTitle() { lock.withLock { titleAccepted }?() }

    func onTitleAccepted(_ action: @escaping @Sendable () -> Void) {
        lock.withLock { if terminal == nil { titleAccepted = action } }
    }

    func stop(_ reason: Status, at time: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) {
        lock.withLock {
            if terminal == nil { terminal = (reason, time) }
            titleAccepted = nil
        }
        wake.continuation.finish()
    }
}

/// ScreenCaptureKit can deliver the last picture of another page after the selected title
/// has already returned. Keep one surface outside the writer until the title stays stable.
/// Confined to the stream's serial callback queue. A restart always gets a new instance.
nonisolated struct MeetingWindowFrameCheck {
    private struct Picture {
        let pixels: CVPixelBuffer
        let pts: CMTime
        let arrival: CMTime
        var readings = 0
    }
    private var picture: Picture?
    private var previous: CMTime?
    private var allowedFrom: CMTime?
    private var quietSince: CMTime?
    private var held = false
    private var notified = false

    mutating func observe(allowed: Bool, at now: CMTime, input: MeetingWindowVideoInput,
                          source: any MeetingWindowVideoSource, pixels: CVPixelBuffer? = nil,
                          pts: CMTime = .invalid, isCurrent: () -> Bool = { true }) {
        guard input.end == nil, isCurrent() else { picture = nil; return }
        let gap = previous.map { (now - $0).seconds } ?? 0
        previous = now
        let missed = gap < 0 || gap >= 0.045
        // A still slide needs another stream only after observed silence. Timing
        // from the first dropped frame mistakes continuing motion for a lost slide.
        let lostSlide = !missed && pixels == nil && picture == nil && quietSince.map { (now - $0).seconds >= 0.35 } == true
        // After a real change the stability interval must be fully observed.
        guard allowed, !lostSlide, !(held && missed) else {
            picture = nil
            quietSince = nil
            if !held || notified {
                if allowed { input.log?.wait(.readingsLate) }
                input.hold(at: now)
            }
            held = true
            notified = false
            return
        }
        if held {
            // Only the replacement stream may provide new pixels after the stability delay.
            if !notified { input.offer(nil, at: now) }
            notified = true
            return
        }
        // Matching endpoints cannot rule out a tab switch and return inside
        // the gap. Keep the last approved picture, never a blind-interval surface.
        if missed { allowedFrom = now }
        if missed || (pixels != nil && allowedFrom.map { pts < $0 } == true) {
            if picture != nil || pixels != nil || quietSince != nil {
                if picture != nil { input.log?.missedPicture() }
                if pixels != nil { input.log?.missedPicture() }
                quietSince = now
                picture = nil
                input.stoppedCheckingPicture()
            }
            return
        }
        if let pixels {
            guard pts.isNumeric else { return }
            quietSince = nil
            input.beganCheckingPicture()
            picture = Picture(pixels: pixels, pts: pts, arrival: now)
            return
        }
        guard var candidate = picture else { return }
        candidate.readings += 1
        guard candidate.readings >= 2, (now - candidate.arrival).seconds >= 0.025 else {
            picture = candidate
            return
        }
        picture = nil
        input.offer(candidate.pixels, at: candidate.pts, from: source, isCurrent: isCurrent)
    }
}

/// The audio stream can follow a relaunched application, change displays and capture
/// all system audio. Its filters and 2x2 surfaces are never valid video sources.
final nonisolated class MeetingWindowScreenSource: NSObject, MeetingWindowVideoSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    typealias Status = MeetingWindowMovie.Status
    private let window: MeetingVideoWindow
    // Title checks have a 45 ms deadline. Keep encoding off this queue.
    private let queue = DispatchQueue(label: "MeetingWindowScreenSource", qos: .userInitiated)
    // Only the capture task owns the timer. Frame state is confined to queue.
    private var titleTimer: DispatchSourceTimer?
    private var frameCheck = MeetingWindowFrameCheck()
    private let lock = NSLock()
    private var input: MeetingWindowVideoInput?
    private var stream: SCStream?
    private var capture: (filter: SCContentFilter, configuration: SCStreamConfiguration)?
    /// Callbacks of a stream that was replaced count for nothing.
    private var live: ObjectIdentifier?
    private var acceptedTitle: String?

    init(window: MeetingVideoWindow) { self.window = window }

    private static func identity(_ window: SCWindow, generation: UUID, screen: Bool = false) -> MeetingVideoWindow? {
        guard let owner = window.owningApplication, owner.processID != ProcessInfo.processInfo.processIdentifier,
              !owner.bundleIdentifier.isEmpty, window.isOnScreen, window.windowLayer == 0,
              window.frame.width >= (screen ? 2 : MeetingWindowSelector.minimumWidth),
              window.frame.height >= (screen ? 2 : MeetingWindowSelector.minimumHeight) else { return nil }
        let title = window.title ?? ""
        guard screen || !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return .init(
            id: window.windowID,
            processID: owner.processID,
            bundleID: owner.bundleIdentifier,
            application: owner.applicationName,
            title: title,
            generation: generation
        )
    }

    private static func visibleContent() async throws -> SCShareableContent {
        try Task.checkCancellation()
        guard CGPreflightScreenCaptureAccess() else { throw Status.permission }
        let result = await MeetingSupervisedTimeout.run(seconds: 5) {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                return Result<SCShareableContent, Status>.success(content)
            } catch {
                return .failure(MeetingScreenCaptureRecoveryPolicy.isPermissionFailure(error) ? .permission : .unavailable)
            }
        }
        try Task.checkCancellation()
        guard let result else { throw Status.unavailable }
        return try result.get()
    }

    private static func visibleContent(profile: PrivateProfileSnapshot) async throws -> SCShareableContent {
        guard PrivateProfileStorage.acceptsNewWork, PrivateProfileStorage.isReadable(profile) else { throw Status.profile }
        let content = try await visibleContent()
        guard PrivateProfileStorage.acceptsNewWork, PrivateProfileStorage.isReadable(profile) else { throw Status.profile }
        return content
    }

    static func choices(for source: MeetingApplicationIdentity?, profile: PrivateProfileSnapshot) async throws -> [MeetingVideoWindow] {
        let content = try await visibleContent(profile: profile)
        return content.windows.compactMap { identity($0, generation: profile.generation) }.filter { $0.belongs(to: source) }
    }

    private static func currentDisplay(_ id: UInt32) -> MeetingVideoWindow.Display? {
        guard CGDisplayIsActive(id) != 0 else { return nil }
        let frame = CGDisplayBounds(id)
        guard !frame.isEmpty else { return nil }
        return .init(id: id, bounds: .init(rect: frame), rotation: CGDisplayRotation(id), serial: CGDisplaySerialNumber(id))
    }

    private static func processStart(_ pid: Int32) -> UInt64? {
        var info = proc_bsdinfo()
        let size = MemoryLayout<proc_bsdinfo>.size
        guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(size)) == size,
              info.pbi_pid == UInt32(pid) else { return nil }
        return info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
    }

    /// Called only by the explicit screen picker. The ordinary meeting picker stays scoped to its audio owner.
    static func screenChoices(profile: PrivateProfileSnapshot) async throws -> [MeetingVideoWindow] {
        let content = try await visibleContent(profile: profile)
        let displays = content.displays.compactMap { currentDisplay($0.displayID) }
        let windows = content.windows.compactMap { window in
            identity(window, generation: profile.generation, screen: true).map { ($0, window.frame) }
        }
        return screenChoices(displays: displays, windows: windows, generation: profile.generation, processStart: processStart)
    }

    static func screenChoices(displays: [MeetingVideoWindow.Display], windows: [(MeetingVideoWindow, CGRect)],
                              generation: UUID, processStart: (Int32) -> UInt64?) -> [MeetingVideoWindow] {
        let eligible = windows.compactMap { window, frame -> (MeetingVideoWindow, CGRect, UInt64)? in
            guard window.processID > 1, window.generation == generation, let started = processStart(window.processID) else { return nil }
            return (window, frame, started)
        }
        var result: [MeetingVideoWindow] = []
        for display in displays {
            let size = display.frame.size
            let label = "\(Int(size.width)) × \(Int(size.height))"
            result.append(.init(
                id: display.id,
                processID: 0,
                bundleID: "",
                application: "",
                title: label,
                generation: generation,
                screenSelection: .display(display)
            ))
            var seen = Set<Int32>()
            for (window, frame, started) in eligible where display.frame.intersects(frame) && seen.insert(window.processID).inserted {
                result.append(.init(
                    id: UInt32(window.processID),
                    processID: window.processID,
                    bundleID: window.bundleID,
                    application: window.application,
                    title: window.application,
                    generation: generation,
                    screenSelection: .application(display, startedMicros: started)
                ))
            }
        }
        for (var window, _, started) in eligible {
            guard !window.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            window.screenSelection = .window(startedMicros: started)
            result.append(window)
        }
        return result
    }

    func verify() throws {
        try verify(log: lock.withLock { input?.log })
    }

    private func verify(log: MeetingWindowVideoLog?, requireVisible: Bool = false) throws {
        guard CGPreflightScreenCaptureAccess() else { throw Status.permission }
        let display = window.displayID.flatMap(Self.currentDisplay)
        let started = window.screenSelection != nil && window.processID > 0 ? Self.processStart(window.processID) : nil
        guard window.matchesSource(currentDisplay: display, startedMicros: started) else { throw Status.windowChanged }
        guard window.screenTarget == nil || window.screenTarget == .window else { return }
        try verifyWindowRow(currentRow(), requireVisible: requireVisible, log: log)
    }

    /// The row has already been matched to the selected window ID and process.
    func verifyWindowRow(_ row: [String: Any]?, requireVisible: Bool, log: MeetingWindowVideoLog?) throws {
        // Never follow a title change, even when recording a silent browser window. The window may show the
        // chosen page again, so this holds the picture and only a closed window ends the video. Another Space
        // or a full-screen app does not change what the window shows.
        guard let row else { throw Status.windowChanged }
        if requireVisible && row[kCGWindowIsOnscreen as String] as? Bool != true {
            throw hiddenWindow(log)
        }
        guard permitsObservedTitle(row[kCGWindowName as String] as? String, log: log) else { throw Status.waiting }
    }

    private func hiddenWindow(_ log: MeetingWindowVideoLog?) -> Status {
        log?.wait(.windowHidden)
        return .waiting
    }

    /// Nil when the chosen window is gone or belongs to another process.
    private func currentRow() -> [String: Any]? {
        guard let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, window.id) as? [[String: Any]],
              rows.count == 1, let row = rows.first,
              row[kCGWindowNumber as String] as? UInt32 == window.id,
              row[kCGWindowOwnerPID as String] as? Int32 == window.processID else { return nil }
        return row
    }

    func permitsObservedTitle(_ title: String?, log: MeetingWindowVideoLog?) -> Bool {
        guard let title, !title.isEmpty else {
            log?.wait(.windowHidden)
            return false
        }
        guard permits(title: title) else {
            log?.wait(.titleDiffers)
            return false
        }
        return true
    }

    func permits(title: String) -> Bool {
        window.matchesWindow(id: window.id, pid: window.processID, title: title) || lock.withLock { acceptedTitle == title }
    }

    func acceptCurrentTitle() {
        guard let row = currentRow(), row[kCGWindowIsOnscreen as String] as? Bool == true,
              let title = row[kCGWindowName as String] as? String else { return }
        accept(title: title)
    }

    func accept(title: String) {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        lock.withLock { acceptedTitle = title }
    }

    private func selection(in content: SCShareableContent, log: MeetingWindowVideoLog?) throws -> (filter: SCContentFilter, size: CGSize) {
        if let target = window.display {
            guard let display = content.displays.first(where: { $0.displayID == target.id && $0.frame == target.frame })
            else { throw Status.windowChanged }
            if window.screenTarget == .application {
                guard let app = content.applications.first(where: {
                    $0.processID == window.processID && $0.bundleIdentifier == window.bundleID
                }) else { throw Status.windowChanged }
                let filter = SCContentFilter(display: display, including: [app], exceptingWindows: [])
                filter.includeMenuBar = false
                return (filter, target.frame.size)
            }
            return (SCContentFilter(display: display, excludingWindows: []), target.frame.size)
        }
        // The list has only windows of the current Space. `verify` tells a hidden window from a closed one.
        guard let selected = content.windows.first(where: { $0.windowID == window.id }),
              let identity = Self.identity(selected, generation: window.generation, screen: window.screenTarget == .window)
        else { throw hiddenWindow(log) }
        try verifySelectedWindow(identity, log: log)
        return (SCContentFilter(desktopIndependentWindow: selected), selected.frame.size)
    }

    /// The shareable content snapshot can change between the initial row check and selection.
    func verifySelectedWindow(_ identity: MeetingVideoWindow, log: MeetingWindowVideoLog?) throws {
        guard identity.bundleID == window.bundleID, identity.processID == window.processID else { throw Status.windowChanged }
        guard permitsObservedTitle(identity.title, log: log) else { throw Status.waiting }
    }

    func configuration(size: CGSize, quality: MeetingVideoQuality) -> (SCStreamConfiguration, MeetingVideoEncoding) {
        let encoding = MeetingVideoEncoding(size: window.sourceRect?.size ?? size, quality: quality,
                                           screenRecording: window.screenTarget != nil)
        let config = SCStreamConfiguration()
        config.width = encoding.width
        config.height = encoding.height
        config.scalesToFit = true
        config.minimumFrameInterval = CMTime(value: 1, timescale: encoding.fps)
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.queueDepth = 3
        config.showsCursor = window.screenTarget != nil
        config.capturesAudio = false
        config.captureMicrophone = false
        config.includeChildWindows = false
        if let sourceRect = window.sourceRect { config.sourceRect = sourceRect }
        return (config, encoding)
    }

    func start(_ input: MeetingWindowVideoInput, quality: MeetingVideoQuality) async throws -> MeetingVideoEncoding {
        // Check visibility and title in one WindowServer snapshot before fetching the full list.
        try verify(log: input.log, requireVisible: true)
        let selection = try await selection(in: Self.visibleContent(), log: input.log)
        try verify(log: input.log)
        guard input.end == nil, PrivateProfileStorage.acceptsNewWork,
              PrivateProfileStorage.current.generation == window.generation else { throw Status.profile }
        let (config, encoding) = configuration(size: selection.size, quality: quality)
        capture = (selection.filter, config)
        try await open(selection.filter, config, input)
        return encoding
    }

    func restart(_ input: MeetingWindowVideoInput) async throws {
        guard let capture else { return }
        await stop()
        guard input.end == nil else { return }
        try await open(capture.filter, capture.configuration, input)
    }

    private func open(_ filter: SCContentFilter, _ config: SCStreamConfiguration, _ input: MeetingWindowVideoInput) async throws {
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try attach(stream, to: input)
        let started = await MeetingSupervisedTimeout.run(seconds: 5) {
            guard input.end == nil else { return false }
            do {
                try await stream.startCapture()
                if input.end != nil { try? await stream.stopCapture() }
                return true
            } catch {
                input.stop(MeetingScreenCaptureRecoveryPolicy.isPermissionFailure(error) ? .permission : .unavailable)
                return false
            }
        }
        guard started == true else { throw Status.unavailable }
    }

    /// Bind callbacks before the first picture. This step never starts a screen capture.
    func attach(_ stream: SCStream, to input: MeetingWindowVideoInput) throws {
        guard self.stream == nil else { throw Status.interrupted }
        self.stream = stream
        lock.withLock {
            self.input = input
            live = ObjectIdentifier(stream)
        }
        if window.screenTarget == nil || window.screenTarget == .window {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self, weak stream] in
                guard let self, let stream else { return }
                self.checkWindow(of: stream)
            }
            timer.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(2))
            titleTimer = timer
            timer.resume()
        }
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
    }

    private func input(of stream: SCStream) -> MeetingWindowVideoInput? {
        lock.withLock { live == ObjectIdentifier(stream) ? input : nil }
    }

    private func checkWindow(of stream: SCStream, pixels: CVPixelBuffer? = nil, pts: CMTime = .invalid) {
        guard let input = input(of: stream), input.end == nil else { return }
        let allowed = permitsObservedTitle(currentRow()?[kCGWindowName as String] as? String, log: input.log)
        frameCheck.observe(
            allowed: allowed,
            at: CMClockGetTime(CMClockGetHostTimeClock()),
            input: input,
            source: self,
            pixels: pixels,
            pts: pts
        ) { self.input(of: stream) === input }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let input = input(of: stream), input.end == nil,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, let status = SCFrameStatus(rawValue: raw) else { return }
        switch status {
        case .complete:
            guard let frame = CMSampleBufferGetImageBuffer(sample) else { return }
            if window.screenTarget == nil || window.screenTarget == .window {
                checkWindow(of: stream, pixels: frame, pts: sample.presentationTimeStamp)
                return
            }
            input.offer(frame, at: sample.presentationTimeStamp, from: self) { self.input(of: stream) === input }
        case .idle, .started: break
        // A minimized or hidden window has no picture for a while. The last one stays until it returns.
        case .blank, .suspended: handleMissingPicture(input)
        default: input.stop(.windowChanged)
        }
    }

    func handleMissingPicture(_ input: MeetingWindowVideoInput) {
        if window.displayID != nil { input.stop(.windowChanged) }
        else { input.log?.wait(.windowHidden) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let denied = MeetingScreenCaptureRecoveryPolicy.isPermissionFailure(error) || !CGPreflightScreenCaptureAccess()
        input(of: stream)?.stop(denied ? .permission : .windowChanged)
    }

    func stop() async {
        lock.withLock {
            input = nil
            live = nil
        }
        guard let stream else { return }
        self.stream = nil
        if let titleTimer {
            titleTimer.cancel()
            self.titleTimer = nil
            // The serial queue orders this before a new stream's callbacks.
            // Stop must never wait for a WindowServer query to return.
            queue.async { [weak self] in self?.frameCheck = MeetingWindowFrameCheck() }
        }
        try? stream.removeStreamOutput(self, type: .screen)
        _ = await MeetingSupervisedTimeout.run(seconds: 3) { try? await stream.stopCapture() }
    }
}

/// Says in the diagnostics log what became of a chosen video. Never a title, an application or a size.
final nonisolated class MeetingWindowVideoLog: Sendable {
    private let target: String
    private let write: @Sendable (String) -> Void
    enum Wait: String { case titleDiffers, readingsLate, windowHidden }
    private let last = OSAllocatedUnfairLock<MeetingWindowMovie.Status?>(initialState: nil)
    private let reason = OSAllocatedUnfairLock<Wait?>(initialState: nil)
    private let late = OSAllocatedUnfairLock(initialState: 0)

    func wait(_ cause: Wait) {
        let changed = reason.withLock { previous in
            defer { previous = cause }
            return previous != cause
        }
        if changed { write("Meeting window_video target=\(target) reason=\(cause.rawValue)") }
    }

    func resumed() { reason.withLock { $0 = nil } }
    func missedPicture() { late.withLock { $0 += 1 } }

    func finish(_ writer: MeetingWindowMovieWriter?) {
        let count = writer?.frameCount ?? 0
        let gap = (writer?.longestGap ?? .zero).convertScale(1000, method: .roundHalfAwayFromZero).value
        write("Meeting window_video target=\(target) frames=\(count) longestGapMs=\(gap) latePictures=\(late.withLock { $0 })")
    }

    init(target: MeetingScreenTarget?,
         write: @escaping @Sendable (String) -> Void = { DebugLogger.shared.info($0, source: "MeetingWindowVideoCapture") }) {
        self.target = target.map { String(describing: $0) } ?? "callWindow"
        self.write = write
    }

    func record(_ status: MeetingWindowMovie.Status) {
        let changed = last.withLock { last in
            defer { last = status }
            return last != status
        }
        if changed { write("Meeting window_video target=\(target) state=\(status.rawValue)") }
    }
}

final nonisolated class MeetingWindowVideoCapture: Sendable {
    typealias Status = MeetingWindowMovie.Status
    typealias Progress = @MainActor @Sendable (Status, Bool) -> Void
    let input: MeetingWindowVideoInput
    private let worker: Task<Status, Never>

    deinit {
        input.stop(.interrupted)
        worker.cancel()
    }

    /// Room recordings have only a microphone. Both sources share the same monotonic clock.
    static func origin(in contexts: [MeetingAudioTrackKind: MeetingRecordingClockContext]) -> CMTime? {
        (contexts[.applicationAudio] ?? contexts[.microphone])?.origin
    }

    static func begin(session: MeetingSession, configuration: MeetingCaptureConfiguration, directory: URL,
                      origin: CMTime?, callVideo: MeetingCallVideoParts = .init()) -> MeetingWindowVideoCapture? {
        let window = configuration.windowVideo, isWanted = callVideo.takeWanted(for: configuration)
        guard window != nil || isWanted else { return nil }
        let profile = PrivateProfileStorage.current
        let log = MeetingWindowVideoLog(target: window?.screenTarget)
        let refusal = window == nil ? callVideo.refusal(for: session) : nil
        guard let origin, refusal == nil, window?.permitsVideo(in: configuration) ?? true,
              session.audioStorageMode == .retainedFiles, session.requiresEncryptedPersistence != true,
              session.retention.audioDeletedAt == nil,
              window.map({ $0.generation == profile.generation }) ?? true, (session.profileOwnership ?? .guest).profileID == profile.id
        else {
            // The user asked for a video, so its absence must not be silent.
            log.record(.restricted)
            Task { @MainActor in
                guard PrivateProfileStorage.isReadable(profile) else { return }
                MeetingWindowVideoIndicator.shared.show(session: session.id, status: .restricted, nearLimit: false, input: nil, reason: refusal)
            }
            return nil
        }
        let input = MeetingWindowVideoInput(log: log)
        let callWindow = window == nil ? callVideo.source(for: session) : nil
        guard let source: any MeetingWindowVideoSource = window.map(MeetingWindowScreenSource.init) ?? callWindow else { return nil }
        return MeetingWindowVideoCapture(
            input: input,
            directory: directory,
            origin: origin,
            source: source,
            quality: { SettingsStore.shared.meetingVideoQuality },
            admitted: { PrivateProfileStorage.acceptsNewWork && PrivateProfileStorage.isReadable(profile) },
            storage: {
                let result = await MeetingVideoStorage.shared.check(session: session, directory: directory, profile: profile)
                switch result {
                case .ready: return false
                case .nearLimit: return true
                case .lowDiskSpace: throw Status.storage
                case .limitReached: throw Status.limitReached
                case .unavailable: throw Status.storageUnavailable
                case .restricted: throw Status.restricted
                }
            },
            progress: { [weak input] status, nearLimit in
                log.record(status)
                guard PrivateProfileStorage.isReadable(profile) else { return }
                MeetingWindowVideoIndicator.shared.show(session: session.id, status: status, nearLimit: nearLimit, input: input, callWindow: callWindow)
            })
    }

    init(input: MeetingWindowVideoInput, directory: URL, origin: CMTime, source: any MeetingWindowVideoSource,
         quality: @escaping @MainActor @Sendable () -> MeetingVideoQuality,
         admitted: @escaping @Sendable () -> Bool,
         storage: @escaping @Sendable () async throws -> Bool,
         now: @escaping @Sendable () -> CMTime = { CMClockGetTime(CMClockGetHostTimeClock()) },
         progress: @escaping Progress) {
        self.input = input
        self.worker = Task.detached(priority: .medium) {
            var writer: MeetingWindowMovieWriter?
            var ticker: Task<Void, Never>?
            do {
                guard input.end == nil, admitted() else { throw Status.profile }
                await progress(.starting, false)
                let selectedQuality = await quality()
                var nearLimit = try await storage()
                guard input.end == nil, admitted() else { throw Status.profile }
                // The page can rename itself between the choice and the first frame. Wait for the chosen window
                // instead of giving the video up for the whole recording.
                input.onTitleAccepted { source.acceptCurrentTitle() }
                var waiting = false
                var encoding: MeetingVideoEncoding?
                while encoding == nil {
                    do {
                        encoding = try await source.start(input, quality: selectedQuality)
                    } catch Status.waiting {
                        if !waiting { await progress(.waiting, nearLimit) }
                        waiting = true
                        try? await Task.sleep(for: .milliseconds(250))
                        if let end = input.end { throw end.0 }
                        guard admitted() else { throw Status.profile }
                    }
                }
                guard let encoding, input.end == nil, admitted() else { throw Status.profile }
                var started = now()
                waiting = false
                // Frames taken while the window showed something else stay out also after it returns.
                var admittedFrom = origin
                var observedChange: UInt64 = 0
                var nextCheck = started + CMTime(seconds: 5, preferredTimescale: 600)
                ticker = Task {
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(1)) } catch { return }
                        input.offer(nil, at: now())
                    }
                }
                for await frame in input.frames {
                    guard input.end == nil else { break }
                    let current = now()
                    let checkedStorage = current >= nextCheck
                    if checkedStorage {
                        nearLimit = try await storage()
                        nextCheck = current + CMTime(seconds: 5, preferredTimescale: 600)
                    }
                    guard input.end == nil, admitted() else { throw Status.profile }
                    let revision = input.holdRevision
                    let newHold = revision != observedChange && !waiting
                    if revision != observedChange { waiting = true }
                    observedChange = revision
                    if newHold || (writer != nil && checkedStorage) {
                        await progress(waiting ? .waiting : .recording, nearLimit)
                        guard input.end == nil, admitted() else { throw Status.profile }
                    }
                    if frame.admission == .held {
                        try writer?.append(nil, at: frame.time)
                        continue
                    }
                    do {
                        // A fresh picture was checked on arrival. Recheck after a suspension,
                        // for idle ticks and for all attempts to come back from a hold.
                        if frame.admission == .unchecked || checkedStorage || waiting { try source.verify() }
                        if waiting {
                            // The title can change before the picture does.
                            try? await Task.sleep(for: .milliseconds(300))
                            guard input.end == nil, admitted() else { throw Status.profile }
                            try source.verify()
                        }
                    } catch Status.waiting {
                        if !waiting { await progress(.waiting, nearLimit) }
                        waiting = true
                        guard input.end == nil, admitted() else { throw Status.profile }
                        try writer?.append(nil, at: frame.time)
                        continue
                    }
                    guard input.end == nil, admitted() else { throw Status.profile }
                    guard input.holdRevision == revision else { continue }
                    if waiting {
                        waiting = false
                        admittedFrom = now()
                        started = admittedFrom
                        try await source.restart(input)
                        guard input.end == nil, admitted() else { throw Status.profile }
                        guard input.holdRevision == revision else { continue }
                        await progress(writer == nil ? .starting : .recording, nearLimit)
                        continue
                    }
                    // A tick already taken out of the mailbox can still be
                    // overtaken by a real picture while storage is suspended.
                    if frame.pixels == nil, input.hasPendingPicture { continue }
                    let pixels = frame.time >= admittedFrom ? frame.pixels : nil
                    if writer == nil {
                        guard pixels != nil, frame.time >= origin else {
                            if (current - started).seconds >= 5 { throw Status.unavailable }
                            continue
                        }
                        writer = try MeetingWindowMovieWriter(directory: directory, origin: origin, encoding: encoding)
                        try writer?.append(pixels, at: frame.time)
                        await progress(.recording, nearLimit)
                    } else {
                        try writer?.append(pixels, at: frame.time)
                    }
                }
            } catch let reason as Status {
                input.stop(reason)
            } catch {
                input.stop(writer == nil ? .unavailable : .codec)
            }
            ticker?.cancel()
            await ticker?.value
            let (reason, end) = input.end ?? (.interrupted, CMClockGetTime(CMClockGetHostTimeClock()))
            async let stopped: Void = source.stop()
            let final = await writer?.finish(at: end, reason: reason) ?? (reason == .completed ? .unavailable : reason)
            await stopped
            input.log?.finish(writer)
            await progress(final, false)
            return final
        }
    }

    /// A meeting gives a limit: its sound is already closed, and a stuck encoder or disk may not hold it.
    /// The file then closes later by itself, and its readable part can be played until then.
    @discardableResult
    func finish(within seconds: Double? = nil) async -> Status {
        input.stop(.completed)
        guard let seconds else { return await worker.value }
        return await MeetingSupervisedTimeout.run(seconds: seconds) { [worker] in await worker.value } ?? .interrupted
    }
}
