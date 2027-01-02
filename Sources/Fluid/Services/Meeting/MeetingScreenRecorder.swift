#if os(macOS)
import AppKit
import AVFoundation
import Combine

/// Screen recordings share the meeting source, encoding, local audio writers and activity lease.
/// The recording is an explicitly local movie. No ASR, calendar, camera or publication work is scheduled.
@MainActor
final class MeetingScreenRecorder: NSObject, ObservableObject {
    static let shared = MeetingScreenRecorder()

    enum Phase: Equatable {
        case idle, starting, recording, finishing, audioOnly
        var busy: Bool { self != .idle }
        var stoppable: Bool { self == .starting || self == .recording || self == .audioOnly }
    }

    struct Request {
        let video: MeetingVideoWindow
        let sound: MeetingApplicationAudioSource?
        let microphone: MeetingMicrophoneIdentity?
        let quality: MeetingVideoQuality
        var hasAudio: Bool { self.sound != nil || self.microphone != nil }

        func validate(for profile: PrivateProfileSnapshot) throws {
            guard self.video.screenTarget != nil, self.video.generation == profile.generation else {
                throw MeetingWindowMovie.Status.profile
            }
            if case let .application(app) = self.sound {
                guard let pid = app.processID, pid > 1, !app.bundleIdentifier.isEmpty,
                      app.capturesAllInstances != true else { throw MeetingCaptureError.applicationNotSelected }
            }
            if let microphone = self.microphone, microphone.captureDeviceID.isEmpty {
                throw MeetingCaptureError.microphoneUnavailable
            }
        }
    }

    /// What a recording takes from the Mac and the open profile.
    struct Parts {
        var allowed: @MainActor () -> Bool = { MeetingScreenRecorder.allowed }
        var policy: @MainActor () async throws -> MeetingCapturePersistencePolicy = {
            try await MeetingSessionStore.shared.prepareCapturePersistencePolicy()
        }
        var microphoneAccess: @MainActor () async -> Bool = { await AVCaptureDevice.requestAccess(for: .audio) }
        var arbiter: @MainActor () -> any MeetingAudioActivityArbitrating = { AppServices.shared.meetingAudioActivityArbiter }
        var files: @MainActor (UUID) throws -> (work: URL, movie: URL) = { try MeetingScreenRecorder.files(id: $0) }
        var used: @MainActor @Sendable (PrivateProfileSnapshot) async throws -> Int64 = {
            try await MeetingVideoStorage.shared.budget(profile: $0).used
        }
        var audio: @MainActor () -> MeetingScreenAudio = { MeetingScreenAudio() }
        var source: @MainActor (MeetingVideoWindow) -> any MeetingWindowVideoSource = { MeetingWindowScreenSource(window: $0) }
        var save: @MainActor (URL, UUID, Date, PrivateProfileSnapshot) async throws -> MeetingSession = {
            try await MeetingScreenHistory.save(movie: $0, id: $1, startedAt: $2, profile: $3)
        }
    }

    private let parts: Parts

    init(parts: Parts = Parts()) {
        self.parts = parts
        super.init()
    }

    @Published private(set) var phase = Phase.idle
    let savedRecording = PassthroughSubject<MeetingSession, Never>()
    @Published private(set) var recovery: URL?
    @Published private(set) var failure: String?
    @Published private(set) var began: Date?
    /// The chosen window shows something else, so the picture stands still.
    @Published private(set) var onHold = false
    private var statusItem: NSStatusItem?
    private var attempt: Task<Void, Never>?
    private var input: MeetingWindowVideoInput?
    private var stopSignal: AsyncStream<Void>.Continuation?
    private var stopping = false
    private var startingInputs = false
    private var currentID: UUID?
    private var resultProfile: PrivateProfileSnapshot?

    static func preferencesAllowVideo(save: Bool, encrypt: Bool, mask: Bool, clean: Bool) -> Bool {
        save && !encrypt && !mask && !clean
    }

    static var allowed: Bool {
        let settings = SettingsStore.shared
        return settings.fluidMeetEnabled && PrivateProfileStorage.acceptsNewWork &&
            self.preferencesAllowVideo(save: settings.meetingSaveAudio, encrypt: settings.meetingEncryptLocalRecordings,
                                       mask: settings.meetingMaskSavedVoices, clean: settings.meetingPIIRedactionEnabled)
    }

    var recoveryFolder: URL? {
        guard let resultProfile, PrivateProfileStorage.isReadable(resultProfile) else { return nil }
        return self.recovery
    }

    func start(_ request: Request) {
        guard !self.phase.busy, self.attempt == nil else { return }
        self.failure = nil
        let profile = PrivateProfileStorage.current
        guard self.parts.allowed(), PrivateProfileStorage.isReadable(profile) else {
            self.failure = MeetingWindowMovie.Status.restricted.message
            return
        }
        do { try request.validate(for: profile) } catch {
            self.failure = MeetingWindowMovie.Status.unavailable.message
            return
        }
        let id = UUID()
        self.resultProfile = profile
        self.currentID = id
        self.recovery = nil
        self.stopping = false
        self.startingInputs = true
        self.phase = .starting
        self.showStop()
        self.attempt = Task { await self.record(request, profile: profile, id: id) }
    }

    func requestStop() {
        guard self.phase.stoppable, !self.stopping else { return }
        self.stopping = true
        if self.startingInputs { self.attempt?.cancel() }
        self.phase = .finishing
        self.input?.stop(.completed)
        self.stopSignal?.finish()
        self.statusItem?.button?.isEnabled = false
    }

    func finishBeforeExit() async {
        self.requestStop()
        await self.attempt?.value
    }

    private func showStop() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            let title = AppLocalization.text("Stop screen recording")
            let image = NSImage(systemSymbolName: "stop.circle.fill", accessibilityDescription: title)
            image?.isTemplate = true
            button.image = image
            button.contentTintColor = .systemRed
            button.toolTip = title
            button.setAccessibilityLabel(title)
            button.target = self
            button.action = #selector(self.menuStop)
        }
        self.statusItem = item
    }

    @objc private func menuStop() { self.requestStop() }

    /// What the video reports while it runs.
    func show(_ state: MeetingWindowMovie.Status, hasAudio: Bool) {
        self.onHold = state == .waiting
        switch state {
        case .starting, .waiting: break
        case .recording:
            if self.began == nil { self.began = Date() }
            self.phase = .recording
        default:
            self.failure = state.message
            if hasAudio && state != .profile && state != .storage {
                self.phase = .audioOnly
                self.began = self.began ?? Date()
            } else { self.requestStop() }
        }
    }

    func recordCurrentTitle() {
        guard self.onHold else { return }
        self.input?.acceptCurrentTitle()
    }

    private func reset() {
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
        self.statusItem = nil
        self.input = nil
        self.stopSignal = nil
        self.began = nil
        self.onHold = false
        self.attempt = nil
        self.startingInputs = false
        self.phase = .idle
        self.currentID = nil
    }

    private func check(_ profile: PrivateProfileSnapshot) throws {
        try Task.checkCancellation()
        guard !self.stopping else { throw CancellationError() }
        guard self.parts.allowed(), PrivateProfileStorage.isReadable(profile) else { throw MeetingWindowMovie.Status.profile }
    }

    private func record(_ request: Request, profile: PrivateProfileSnapshot, id: UUID) async {
        defer { self.reset() }
        let arbiter = self.parts.arbiter()
        var lease: MeetingAudioActivityLease?
        let audio = self.parts.audio()
        var scratch: URL?
        var hasStarted = false
        do {
            try self.check(profile)
            let policy = try await self.parts.policy()
            guard !policy.requiresEncryptedPersistence, !policy.requiresPIIRedaction else {
                throw MeetingWindowMovie.Status.restricted
            }
            if request.microphone != nil {
                guard await self.parts.microphoneAccess() else { throw MeetingCaptureError.microphoneUnavailable }
            }
            try self.check(profile)
            lease = try await arbiter.acquireMeetingCapture()
            try self.check(profile)
            let files = try self.parts.files(id)
            scratch = files.work
            let limit = SettingsStore.shared.meetingVideoLimitGB
            let used = try await self.parts.used(profile)
            try self.check(profile)
            _ = try Self.checkSpace(at: files.work, limit: limit, used: used)
            let source = self.parts.source(request.video)
            // The page can rename itself during the countdown. The video then waits for it.
            do { try source.verify() } catch MeetingWindowMovie.Status.waiting {}
            let startedAt = Date()
            let origin = CMClockGetTime(CMClockGetHostTimeClock())
            let log = MeetingWindowVideoLog(target: request.video.screenTarget)
            let input = MeetingWindowVideoInput(log: log)
            self.input = input
            let signal = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            self.stopSignal = signal.continuation
            try await audio.start(directory: files.work, source: request.sound, microphone: request.microphone, origin: origin)
            hasStarted = true
            try self.check(profile)
            self.startingInputs = false
            let quality = request.quality
            let video = MeetingWindowVideoCapture(
                input: input,
                directory: files.work,
                origin: origin,
                source: source,
                quality: { quality },
                admitted: { PrivateProfileStorage.acceptsNewWork && PrivateProfileStorage.isReadable(profile) },
                storage: { [used = self.parts.used] in
                    let used = try await used(profile)
                    return try Self.checkSpace(at: files.work, limit: limit, used: used)
                },
                progress: { [weak self] state, _ in
                    log.record(state)
                    guard let self, self.currentID == id, !self.stopping else { return }
                    self.show(state, hasAudio: request.hasAudio)
                }
            )
            for await _ in signal.stream { break }
            self.phase = .finishing
            async let videoResult = video.finish()
            let tracks: [MeetingAudioTrack]
            do { tracks = try await audio.stop() } catch {
                _ = await videoResult
                throw error
            }
            hasStarted = false
            let status = await videoResult
            if let acquired = lease { await arbiter.release(acquired); lease = nil }
            guard PrivateProfileStorage.isReadable(profile), self.parts.allowed() else { throw MeetingWindowMovie.Status.profile }
            if status != .completed { self.failure = status.message }
            guard await MeetingWindowMovie.exists(in: files.work) else { throw status == .completed ? MeetingWindowMovie.Status.unavailable : status }
            let movie = try await MeetingScreenExport.export(
                directory: files.work, tracks: tracks, origin: origin, destination: files.movie,
                admitted: { PrivateProfileStorage.acceptsNewWork && PrivateProfileStorage.isReadable(profile) }
            )
            guard MeetingWindowMovie.isRegular(movie) else { throw MeetingWindowMovie.Status.codec }
            let saved = try await self.parts.save(movie, id, startedAt, profile)
            guard PrivateProfileStorage.isReadable(profile) else { throw MeetingWindowMovie.Status.profile }
            self.savedRecording.send(saved)
            if !Self.audioComplete(tracks, requested: request, loss: audio.continuity.incomplete) {
                self.failure = AppLocalization.text("Some audio may be missing. The original tracks are still available.")
                self.recovery = files.work
            } else if status == .completed {
                try? FileManager.default.removeItem(at: files.work)
            } else { self.recovery = files.work }
        } catch {
            self.input?.stop(.interrupted)
            if hasStarted { _ = try? await audio.stop() }
            if let lease { await arbiter.release(lease) }
            if let scratch {
                if Self.hasMedia(in: scratch) { self.recovery = scratch }
                else { try? FileManager.default.removeItem(at: scratch) }
            }
            if let status = error as? MeetingWindowMovie.Status { self.failure = status.message }
            else if !(error is CancellationError) {
                self.failure = self.recovery == nil ? AppLocalization.text("Could not start screen recording. Check the selected sources and permissions.") :
                    AppLocalization.text("Could not finish the movie. Your original tracks are still available.")
            }
        }
    }

    static func audioComplete(_ tracks: [MeetingAudioTrack], requested: Request, loss: Bool) -> Bool {
        guard !loss, tracks.allSatisfy({ track in
            track.health.droppedSampleCount == 0 && track.health.status != .unavailable && track.health.status != .degraded &&
                !track.chunks.isEmpty && track.chunks.allSatisfy { $0.finalizationState == .finalized && $0.byteCount > 0 }
        }) else { return false }
        let recorded = Set(tracks.map(\.kind))
        return recorded.count == tracks.count &&
            recorded.contains(.applicationAudio) == (requested.sound != nil) &&
            recorded.contains(.microphone) == (requested.microphone != nil)
    }

    nonisolated static func hasMedia(in directory: URL) -> Bool {
        let tracks = directory.appendingPathComponent("tracks")
        guard let contents = try? FileManager.default.contentsOfDirectory(at: tracks, includingPropertiesForKeys: nil) else { return true }
        return contents.contains { !["json", "plist"].contains($0.pathExtension) }
    }

    nonisolated static func checkSpace(at folder: URL, limit: Int, used: Int64 = 0) throws -> Bool {
        let values = try folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        let movie = MeetingWindowMovie.url(in: folder)
        let size = (try? movie.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard used >= 0, size >= 0, used <= Int64.max - Int64(size) else { throw MeetingWindowMovie.Status.storage }
        let budget = MeetingVideoBudget(used: used + Int64(size), free: values.volumeAvailableCapacityForImportantUsage)
        let status = budget.status(limitGB: limit)
        guard status.allowsVideo else { throw status == .limitReached ? MeetingWindowMovie.Status.limitReached : .storage }
        return status == .nearLimit
    }

    nonisolated static func files(id: UUID, movies: URL? = nil) throws -> (work: URL, movie: URL) {
        let manager = FileManager.default
        let base = try movies ?? manager.url(for: .moviesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let folder = base.appendingPathComponent("Pichi Voice", isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw MeetingWindowMovie.Status.storage }
        let work = folder.appendingPathComponent(".capture-" + id.uuidString, isDirectory: true)
        try manager.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            try manager.createDirectory(at: work.appendingPathComponent("tracks"), withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
        } catch {
            try? manager.removeItem(at: work)
            throw error
        }
        return (work, work.appendingPathComponent("recording.mov"))
    }
}
#endif
