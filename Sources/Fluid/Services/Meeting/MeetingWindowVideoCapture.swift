@preconcurrency import AVFoundation
import CoreGraphics
import Darwin
import Foundation
@preconcurrency import ScreenCaptureKit

nonisolated protocol MeetingWindowVideoSource: Sendable {
    func start(_ input: MeetingWindowVideoInput, quality: MeetingVideoQuality) async throws -> MeetingVideoEncoding
    func verify() throws
    func stop() async
}

/// A single-slot mailbox. A busy encoder can shed a picture but never postpone Stop
/// behind a queue of IOSurfaces. The first terminal event closes admission synchronously.
final nonisolated class MeetingWindowVideoInput: @unchecked Sendable {
    typealias Status = MeetingWindowMovie.Status
    struct Frame: @unchecked Sendable {
        let pixels: CVPixelBuffer?
        let time: CMTime
    }
    private let lock = NSLock()
    private var terminal: (Status, CMTime)?
    private var pending: Frame?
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

    func offer(_ pixels: CVPixelBuffer?, at time: CMTime) {
        guard time.isNumeric else { return }
        lock.withLock {
            // An idle screen may never send this slide again. A timer can
            // refresh a previous tick, but only a real frame can replace pixels.
            guard terminal == nil, pixels != nil || pending?.pixels == nil else { return }
            let shouldWake = pending == nil
            pending = Frame(pixels: pixels, time: time)
            if shouldWake { wake.continuation.yield(()) }
        }
    }

    func stop(_ reason: Status, at time: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) {
        lock.withLock {
            if terminal == nil { terminal = (reason, time) }
        }
        wake.continuation.finish()
    }
}

/// The audio stream can follow a relaunched application, change displays and capture
/// all system audio. Its filters and 2x2 surfaces are never valid video sources.
final nonisolated class MeetingWindowScreenSource: NSObject, MeetingWindowVideoSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    typealias Status = MeetingWindowMovie.Status
    private let window: MeetingVideoWindow
    private let queue = DispatchQueue(label: "MeetingWindowScreenSource", qos: .utility)
    private let lock = NSLock()
    private var input: MeetingWindowVideoInput?
    private var stream: SCStream?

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
        guard CGPreflightScreenCaptureAccess() else { throw Status.permission }
        let display = window.displayID.flatMap(Self.currentDisplay)
        let started = window.screenSelection != nil && window.processID > 0 ? Self.processStart(window.processID) : nil
        guard window.matchesSource(currentDisplay: display, startedMicros: started) else { throw Status.windowChanged }
        guard window.screenTarget == nil || window.screenTarget == .window else { return }
        // Never follow a title change, even when recording a silent browser window.
        guard let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, window.id) as? [[String: Any]],
              rows.count == 1, let row = rows.first,
              let id = row[kCGWindowNumber as String] as? UInt32,
              let pid = row[kCGWindowOwnerPID as String] as? Int32,
              row[kCGWindowIsOnscreen as String] as? Bool == true,
              window.matchesWindow(id: id, pid: pid, title: row[kCGWindowName as String] as? String)
        else { throw Status.windowChanged }
    }

    private func selection(in content: SCShareableContent) throws -> (filter: SCContentFilter, size: CGSize) {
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
        guard let selected = content.windows.first(where: { $0.windowID == window.id }),
              let identity = Self.identity(selected, generation: window.generation, screen: window.screenTarget == .window),
              identity.bundleID == window.bundleID,
              window.matchesWindow(id: identity.id, pid: identity.processID, title: identity.title),
              window.screenTarget != nil || identity == window else { throw Status.windowChanged }
        return (SCContentFilter(desktopIndependentWindow: selected), selected.frame.size)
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
        try verify()
        let selection = try await selection(in: Self.visibleContent())
        try verify()
        guard input.end == nil, PrivateProfileStorage.acceptsNewWork,
              PrivateProfileStorage.current.generation == window.generation else { throw Status.profile }
        let (config, encoding) = configuration(size: selection.size, quality: quality)
        let stream = SCStream(filter: selection.filter, configuration: config, delegate: self)
        self.stream = stream
        lock.withLock { self.input = input }
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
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
        return encoding
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let input = lock.withLock({ self.input }), input.end == nil,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int, let status = SCFrameStatus(rawValue: raw) else { return }
        switch status {
        case .complete:
            guard let frame = CMSampleBufferGetImageBuffer(sample) else { return }
            input.offer(frame, at: sample.presentationTimeStamp)
        case .idle, .started: break
        default: input.stop(.windowChanged)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let denied = MeetingScreenCaptureRecoveryPolicy.isPermissionFailure(error) || !CGPreflightScreenCaptureAccess()
        lock.withLock { input }?.stop(denied ? .permission : .windowChanged)
    }

    func stop() async {
        lock.withLock { input = nil }
        guard let stream else { return }
        self.stream = nil
        try? stream.removeStreamOutput(self, type: .screen)
        _ = await MeetingSupervisedTimeout.run(seconds: 3) { try? await stream.stopCapture() }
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
                      origin: CMTime?) -> MeetingWindowVideoCapture? {
        guard let window = configuration.windowVideo else { return nil }
        let profile = PrivateProfileStorage.current
        guard let origin, window.permitsVideo(in: configuration),
              session.audioStorageMode == .retainedFiles, session.requiresEncryptedPersistence != true,
              session.retention.audioDeletedAt == nil,
              profile.generation == window.generation, (session.profileOwnership ?? .guest).profileID == profile.id
        else { return nil }
        let input = MeetingWindowVideoInput()
        let source = MeetingWindowScreenSource(window: window)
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
                guard PrivateProfileStorage.isReadable(profile) else { return }
                MeetingWindowVideoIndicator.shared.show(session: session.id, status: status, nearLimit: nearLimit, input: input)
            })
    }

    init(input: MeetingWindowVideoInput, directory: URL, origin: CMTime, source: any MeetingWindowVideoSource,
         quality: @escaping @MainActor @Sendable () -> MeetingVideoQuality,
         admitted: @escaping @Sendable () -> Bool,
         storage: @escaping @Sendable () async throws -> Bool,
         now: @escaping @Sendable () -> CMTime = { CMClockGetTime(CMClockGetHostTimeClock()) },
         progress: @escaping Progress) {
        self.input = input
        self.worker = Task.detached(priority: .utility) {
            var writer: MeetingWindowMovieWriter?
            var ticker: Task<Void, Never>?
            do {
                guard input.end == nil, admitted() else { throw Status.profile }
                await progress(.starting, false)
                let selectedQuality = await quality()
                var nearLimit = try await storage()
                guard input.end == nil, admitted() else { throw Status.profile }
                let encoding = try await source.start(input, quality: selectedQuality)
                guard input.end == nil, admitted() else { throw Status.profile }
                try source.verify()
                let started = now()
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
                    if current >= nextCheck {
                        nearLimit = try await storage()
                        nextCheck = current + CMTime(seconds: 5, preferredTimescale: 600)
                        if writer != nil { await progress(.recording, nearLimit) }
                    }
                    guard admitted() else { throw Status.profile }
                    try source.verify()
                    guard input.end == nil else { break }
                    if writer == nil {
                        guard frame.pixels != nil, frame.time >= origin else {
                            if (current - started).seconds >= 5 { throw Status.unavailable }
                            continue
                        }
                        writer = try MeetingWindowMovieWriter(directory: directory, origin: origin, encoding: encoding)
                        try writer?.append(frame.pixels, at: frame.time)
                        await progress(.recording, nearLimit)
                    } else {
                        try writer?.append(frame.pixels, at: frame.time)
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
            await progress(final, false)
            return final
        }
    }

    @discardableResult
    func finish() async -> Status {
        input.stop(.completed)
        return await worker.value
    }
}
