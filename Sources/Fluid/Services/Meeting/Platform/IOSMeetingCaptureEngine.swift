#if os(iOS)
@preconcurrency import AVFoundation
import CoreMedia
import Foundation

/// A hardware or explicit DEBUG file producer shares the same capture lifecycle and sinks.
nonisolated protocol IOSMeetingCaptureRuntime: Sendable {
    func start() async throws
    func stop() async throws
    func healthSnapshot() -> MeetingTrackHealth
}

extension Notification.Name {
    /// Posted with the meeting's id once its microphone has stopped and its audio files are closed.
    static let pichiMeetingAudioSaved = Notification.Name("PichiMeetingAudioSaved")
}

/// iPad/iPhone adapter for the existing meeting lifecycle. Shipping builds capture only the
/// microphone; another application's presentation audio is never a system-audio track.
actor IOSMeetingCaptureEngine: MeetingCaptureControlling {
    typealias MemoryConsumerFactory = @MainActor @Sendable (
        MeetingSession, MeetingCaptureConfiguration, MeetingAudioTrack, @escaping @Sendable (MeetingCaptureEvent) -> Void
    ) async throws -> any MeetingMemoryAudioConsuming

    private struct Capture: Sendable {
        let sessionID: MeetingSessionID
        let runtime: any IOSMeetingCaptureRuntime
        let writer: MeetingAudioChunkWriter?
        let memoryConsumer: (any MeetingMemoryAudioConsuming)?
        var track: MeetingAudioTrack
        /// Stop reports deferrals and coverage gaps independently of coordinator event delivery.
        let continuity: MeetingCaptureContinuityState
    }

    /// Whether the media services were lost or restarted while a microphone stood prepared. Its engine
    /// is dead then, although the route looks unchanged, and nothing listens to the input before it starts.
    private final class ResetWatch: @unchecked Sendable {
        private let center: NotificationCenter
        private let lock = NSLock()
        private var seen = false
        private var observers: [NSObjectProtocol] = []

        init(_ center: NotificationCenter) {
            self.center = center
            self.observers = [AVAudioSession.mediaServicesWereLostNotification,
                              AVAudioSession.mediaServicesWereResetNotification].map { name in
                center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                    self?.lock.withLock { self?.seen = true }
                }
            }
        }

        deinit { self.observers.forEach(self.center.removeObserver) }

        var happened: Bool { self.lock.withLock { self.seen } }
    }

    /// A microphone got ready ahead of its recording, and the free space asked for meanwhile.
    private struct Preparation: Sendable {
        let sessionID: MeetingSessionID
        let microphone: MeetingMicrophoneIdentity
        let input: any IOSMeetingAudioInput
        let ready: Task<Void, Never>
        let freeSpace: Task<MeetingPCMStoragePolicy.FreeSpace?, Never>
        let resets: ResetWatch
    }

    private var preparation: Preparation?
    /// Preparing and giving back stay in order, away from the actor: both block on the audio session.
    private let preparationQueue = DispatchQueue(label: "pichi.meeting.input-preparation", qos: .userInitiated)
    private let memoryConsumerFactory: MemoryConsumerFactory?
    private let freeSpace: @Sendable (URL) throws -> MeetingPCMStoragePolicy.FreeSpace
#if DEBUG
    // The source selection is frozen when the real application composes its capture owner.
    private let debugFileInput: Result<IOSMeetingDebugFileInput?, Error>
    /// Replaces only the hardware: the runtime, writer and recovery stay the shipping ones.
    private var substituteInput: (input: any IOSMeetingAudioInput, notifications: NotificationCenter)?
#endif
    private var active: Capture?
    private var starting = false
    private var terminating = false
    private var stopTask: Task<MeetingCaptureStopResult, Error>?
    private var startTask: Task<MeetingCaptureStartResult, Error>?

    init(memoryConsumerFactory: MemoryConsumerFactory? = nil) {
        self.memoryConsumerFactory = memoryConsumerFactory
        self.freeSpace = { try .init(at: $0) }
#if DEBUG
        self.debugFileInput = Result { try IOSMeetingDebugFileInput.requested() }
#endif
    }

#if DEBUG
    init(debugFileInput: IOSMeetingDebugFileInput, memoryConsumerFactory: MemoryConsumerFactory? = nil) {
        self.debugFileInput = .success(debugFileInput)
        self.freeSpace = { try .init(at: $0) }
        self.memoryConsumerFactory = memoryConsumerFactory
    }

    init(audioInput: any IOSMeetingAudioInput, notifications: NotificationCenter,
         freeSpace: @escaping @Sendable (URL) throws -> MeetingPCMStoragePolicy.FreeSpace = { try .init(at: $0) },
         memoryConsumerFactory: MemoryConsumerFactory? = nil) {
        self.freeSpace = freeSpace
        self.debugFileInput = .success(nil)
        self.substituteInput = (audioInput, notifications)
        self.memoryConsumerFactory = memoryConsumerFactory
    }
#endif

    func preflightPermissions() async throws {
#if DEBUG
        if self.substituteInput != nil { return }
        if let input = try self.debugFileInput.get() { try input.validateFile(); return }
#endif
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return
        case .denied: throw MeetingCaptureError.microphonePermissionDenied
        case .undetermined:
            let granted = await withCheckedContinuation { continuation in
                AVAudioApplication.requestRecordPermission { continuation.resume(returning: $0) }
            }
            guard granted else { throw MeetingCaptureError.microphonePermissionDenied }
        @unknown default: throw MeetingCaptureError.microphonePermissionDenied
        }
    }

    func prepareInput(sessionID: MeetingSessionID, configuration: MeetingCaptureConfiguration) async {
        guard !self.starting, self.active == nil, self.stopTask == nil, self.preparation == nil,
              configuration.mode == .inRoom, let input = self.inputToPrepare(configuration.microphone) else { return }
        var notifications = NotificationCenter.default
#if DEBUG
        if let substituteInput { notifications = substituteInput.notifications }
#endif
        let resets = ResetWatch(notifications)
        let queue = self.preparationQueue
        let ready = Task {
            await Self.run(on: queue) {
                do { try input.prepare() } catch {
                    // `start` does the same work again and reports what stands in its way.
                    DebugLogger.shared.warning("microphone_prepare_failed code=\((error as NSError).code)", source: "IOSMeetingCaptureEngine")
                }
            }
        }
        let storesFiles = (configuration.audioStorageMode ?? .retainedFiles) == .retainedFiles
        let ask = self.freeSpace
        let freeSpace = Task.detached(priority: .userInitiated) {
            storesFiles ? try? ask(URL(fileURLWithPath: NSHomeDirectory())) : nil
        }
        self.preparation = Preparation(sessionID: sessionID, microphone: configuration.microphone,
                                       input: input, ready: ready, freeSpace: freeSpace, resets: resets)
    }

    func discardPreparedInput(sessionID: MeetingSessionID) async {
        guard let preparation = self.preparation, preparation.sessionID == sessionID else { return }
        self.preparation = nil
        await preparation.ready.value
        await Self.run(on: self.preparationQueue) {
            do { try preparation.input.shutdown() } catch {
                DebugLogger.shared.warning("audio_restore_failed_unused code=\((error as NSError).code)", source: "IOSMeetingCaptureEngine")
            }
        }
    }

    private func inputToPrepare(_ microphone: MeetingMicrophoneIdentity) -> (any IOSMeetingAudioInput)? {
#if DEBUG
        guard case let .success(debugInput) = self.debugFileInput, debugInput == nil else { return nil }
        if let substituteInput { return substituteInput.input }
#endif
        guard AVAudioApplication.shared.recordPermission == .granted else { return nil }
        return IOSMeetingSystemAudioInput(microphone: microphone)
    }

    private static func run(on queue: DispatchQueue, _ body: @escaping @Sendable () -> Void) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { body(); continuation.resume() }
        }
    }

    func start(
        session: MeetingSession,
        configuration: MeetingCaptureConfiguration,
        sessionDirectory: URL,
        eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void,
        liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)? = nil
    ) async throws -> MeetingCaptureStartResult {
        guard self.startTask == nil else { throw MeetingCaptureError.captureAlreadyActive }
        // As on macOS: the coordinator also shuts capture down after a failed start or stop, not only
        // at quit. That refusal belongs to the start it interrupted, never to the next recording.
        self.terminating = false
        let operation = Task {
            try await self.performStart(session: session, configuration: configuration,
                sessionDirectory: sessionDirectory, eventHandler: eventHandler, liveAudioHandler: liveAudioHandler)
        }
        self.startTask = operation
        defer { self.startTask = nil }
        do {
            return try await withTaskCancellationHandler { try await operation.value } onCancel: { operation.cancel() }
        } catch {
            await self.discardPreparedInput(sessionID: session.id)
            throw error
        }
    }

    private func performStart(
        session: MeetingSession,
        configuration: MeetingCaptureConfiguration,
        sessionDirectory: URL,
        eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void,
        liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?
    ) async throws -> MeetingCaptureStartResult {
        try Task.checkCancellation()
        try configuration.validate()
        guard !self.terminating else { throw MeetingCaptureError.captureStartFailed(AppLocalization.text("The app is shutting down.")) }
        guard self.active == nil, !self.starting, self.stopTask == nil else { throw MeetingCaptureError.captureAlreadyActive }
        guard configuration.mode == .inRoom, configuration.application == nil else {
            throw MeetingCaptureError.captureStartFailed(AppLocalization.text("Only in-room microphone capture is available on this platform."))
        }
#if DEBUG
        let debugInput = try self.debugFileInput.get()
        let requiresMicrophonePermission = debugInput == nil && self.substituteInput == nil
#else
        let requiresMicrophonePermission = true
#endif
        guard !requiresMicrophonePermission || AVAudioApplication.shared.recordPermission == .granted else {
            throw MeetingCaptureError.microphonePermissionDenied
        }
        self.starting = true
        defer { self.starting = false }
        var timing = IOSMeetingStartTiming()
        let continuity = MeetingCaptureContinuityState()
        let downstream = eventHandler
        let eventHandler: @Sendable (MeetingCaptureEvent) -> Void = { event in
            continuity.observe(event); downstream(event)
        }
        let track = MeetingAudioTrack(id: UUID(), kind: .microphone,
                                      sourceIdentifier: configuration.microphone.captureDeviceID,
                                      sourceDisplayName: configuration.microphone.displayName,
                                      format: MeetingAudioFormat(codec: "lpcm-f32", sampleRate: 16_000, channelCount: 1, bitRate: nil),
                                      timebase: session.timebase, health: .waiting, chunks: [],
                                      captureMethod: .audioEngine)
        let writer: MeetingAudioChunkWriter?
        let memoryConsumer: (any MeetingMemoryAudioConsuming)?
        let requiresConsumer = configuration.audioStorageMode == .memoryOnly
            || configuration.effectiveSpeakerProcessingMode == .streaming
        if requiresConsumer, self.memoryConsumerFactory == nil {
            throw MeetingCaptureError.captureStartFailed(AppLocalization.text("In-memory transcription is not available for this attempt."))
        }
        switch configuration.audioStorageMode ?? .retainedFiles {
        case .retainedFiles:
            // This branch is the only place that constructs any audio-file owner.
            try Self.protectSessionDirectory(sessionDirectory)
            let required = MeetingPCMStoragePolicy.requiredFreeBytesForMobileCapture()
            var space: MeetingPCMStoragePolicy.FreeSpace?
            if let preparation = self.preparation, preparation.sessionID == session.id {
                space = await preparation.freeSpace.value
            }
            // Only a clear yes is taken from the earlier answer; anything else is asked again, here.
            if space?.holds(required) != true { space = try self.freeSpace(sessionDirectory) }
            if let space, (space.reclaimable ?? -1) < required {
                DebugLogger.shared.warning("free_space_answer reclaimable=\(space.reclaimable ?? -1) unused=\(space.unused ?? -1) required=\(required)", source: "IOSMeetingCaptureEngine")
            }
            guard space?.holds(required) == true else { throw MeetingCaptureError.insufficientDiskSpace }
            writer = try MeetingAudioChunkWriter(track: track, sessionDirectory: sessionDirectory,
                                                chunkDuration: configuration.chunkDuration, eventHandler: eventHandler,
                                                maskSavedVoices: configuration.maskSavedVoices == true)
            timing.mark("writer")
            if configuration.effectiveSpeakerProcessingMode == .streaming, let memoryConsumerFactory {
                do { memoryConsumer = try await memoryConsumerFactory(session, configuration, track, eventHandler) }
                catch {
                    if Task.isCancelled { _ = await writer?.stop(); throw error }
                    // The file holds the recording, as on macOS: live text that could not be
                    // prepared is the same deferral as one that ends mid-recording, and Stop
                    // takes one pass over the saved audio.
                    memoryConsumer = nil
                    DebugLogger.shared.warning("live_transcription_deferred_at_start sessionTrack=\(track.id) errorType=\(String(reflecting: type(of: error)))", source: "IOSMeetingCaptureEngine")
                    eventHandler(.interrupted(kind: .liveTranscriptionDeferred, trackID: nil,
                        detail: AppLocalization.text("Audio recording continues. Live transcription will be retried later.")))
                }
            } else { memoryConsumer = nil }
        case .memoryOnly:
            guard let memoryConsumerFactory else {
                throw MeetingCaptureError.captureStartFailed(AppLocalization.text("In-memory transcription is not available for this attempt."))
            }
            writer = nil
            memoryConsumer = try await memoryConsumerFactory(session, configuration, track, eventHandler)
        }
        timing.mark("files")
        var audioInput: (any IOSMeetingAudioInput)?
        var notifications = NotificationCenter.default
#if DEBUG
        if let substituteInput { audioInput = substituteInput.input; notifications = substituteInput.notifications }
#endif
        var preparedInput: (any IOSMeetingAudioInput)?
        if let preparation = self.preparation, preparation.sessionID == session.id {
            if preparation.microphone == configuration.microphone {
                self.preparation = nil
                await preparation.ready.value
                if preparation.resets.happened {
                    await Self.run(on: self.preparationQueue) { preparation.input.rebuild() }
                }
                preparedInput = preparation.input
                audioInput = preparation.input
                timing.mark("prepared")
            } else { await self.discardPreparedInput(sessionID: session.id) }
        }
        // Without files the audio exists only in its consumer, and only streaming recognition takes
        // the jump in time a pause leaves. The other refuses the first sample after it, so such a
        // recording ends at the interruption instead of claiming that it resumed.
        let resumes = writer != nil || configuration.effectiveSpeakerProcessingMode == .streaming
        func microphoneRuntime() throws -> IOSMeetingMicrophoneRuntime {
            try IOSMeetingMicrophoneRuntime(trackID: track.id, microphone: configuration.microphone,
                writer: writer, memoryConsumer: memoryConsumer,
                eventHandler: eventHandler, liveAudioHandler: liveAudioHandler,
                resumesAfterInterruption: resumes, input: audioInput, notifications: notifications)
        }
        func makeRuntime() throws -> any IOSMeetingCaptureRuntime {
#if DEBUG
            if let debugInput {
                return try IOSMeetingDebugFileRuntime(input: debugInput, trackID: track.id,
                    originHostTime: session.timebase.startedHostTime, writer: writer,
                    memoryConsumer: memoryConsumer, eventHandler: eventHandler, liveAudioHandler: liveAudioHandler)
            }
#endif
            return try microphoneRuntime()
        }
        let runtime: any IOSMeetingCaptureRuntime
        do { runtime = try makeRuntime() }
        catch {
            try? preparedInput?.shutdown()
            _ = await writer?.stop()
            try? await memoryConsumer?.finish()
            throw error
        }
        do {
            try Task.checkCancellation()
            guard !self.terminating else { throw CancellationError() }
            try await runtime.start()
            timing.mark("input")
            DebugLogger.shared.info("capture_start_timing session=\(session.id) \(timing.line)", source: "IOSMeetingCaptureEngine")
            try Task.checkCancellation()
            guard !self.terminating else { throw CancellationError() }
        } catch {
            try? await runtime.stop()
            _ = await writer?.stop()
            try? await memoryConsumer?.finish()
            throw error
        }
        self.active = Capture(sessionID: session.id, runtime: runtime, writer: writer,
                              memoryConsumer: memoryConsumer, track: track, continuity: continuity)
        return MeetingCaptureStartResult(tracks: [track], firstPresentationTime: nil)
    }

    func stop(sessionID: MeetingSessionID) async throws -> MeetingCaptureStopResult {
        guard let active = self.active else { throw MeetingCaptureError.noActiveCapture }
        guard active.sessionID == sessionID else { throw MeetingCaptureError.wrongActiveSession }
        if let stopTask { return try await stopTask.value }
        let task = Task<MeetingCaptureStopResult, Error> {
            var failure: Error?
            do { try await active.runtime.stop() } catch { failure = error }
            // Recording ends when the audio runtime joins, before writer/model finalization.
            // Keep this same boundary on partial failure; inference latency is not capture time.
            let stoppedAt = Date()
            var track: MeetingAudioTrack
            if let writer = active.writer { track = await writer.stop() } else {
                track = active.track
                track.health = active.runtime.healthSnapshot()
                track.health.status = .stopped
            }
            // The sound is on disk and the microphone is off: an app that asked for the stop can
            // have the person back while the rest of the text is recognized.
            if failure == nil, active.writer != nil {
                NotificationCenter.default.post(name: .pichiMeetingAudioSaved, object: active.sessionID)
            }
            var consumerFailure: Error?
            do { try await active.memoryConsumer?.finish() } catch { consumerFailure = error }
            // With a file, the files hold the whole recording, as on macOS. A live consumer
            // failure, reported while recording or first at this finish, is a live-text
            // deferral for the saved-audio pass, not a Stop failure. Without a file it is one.
            let deferred = active.writer != nil && (active.continuity.transcriptionDeferred || consumerFailure != nil)
            if let consumerFailure, active.writer == nil { failure = failure ?? consumerFailure }
            let result = MeetingCaptureStopResult(
                tracks: [track],
                stoppedAt: stoppedAt,
                transcriptionDeferred: deferred,
                liveCoverageIncomplete: active.continuity.liveCoverageIncomplete,
                liveAudioShed: active.continuity.liveAudioShed)
            if let failure { throw MeetingCaptureError.captureStopFailed(failure.localizedDescription, partialResult: result) }
            return result
        }
        self.stopTask = task
        do {
            let result = try await task.value
            self.active = nil
            self.stopTask = nil
            return result
        } catch {
            self.active = nil
            self.stopTask = nil
            throw error
        }
    }

    func shutdownForTermination() async {
        self.terminating = true
        let starting = self.startTask
        starting?.cancel()
        _ = await starting?.result
        if let preparation { await self.discardPreparedInput(sessionID: preparation.sessionID) }
        if let active { _ = try? await self.stop(sessionID: active.sessionID) }
    }

    /// Input discovery uses the same identity value as macOS. The selected UID is frozen in
    /// configuration; capture refuses silent substitution if a wired/Bluetooth input disappears.
    @MainActor static func microphoneSnapshot() async -> MeetingMicrophoneCatalogSnapshot {
#if DEBUG
        if IOSMeetingDebugFileInput.isRequested {
            return .init(identities: [IOSMeetingDebugFileInput.identity],
                         defaultCoreAudioUID: IOSMeetingDebugFileInput.identity.coreAudioUID)
        }
#endif
        let session = AVAudioSession.sharedInstance()
        let savedCategory = session.category
        let savedMode = session.mode
        let savedOptions = session.categoryOptions
        var temporarilyConfigured = false
        if (session.availableInputs ?? []).isEmpty, session.category != .playAndRecord, session.category != .record {
            // Input enumeration depends on the category. Do not activate the session or open the
            // microphone merely to display Settings; start() owns actual activation after consent.
            do {
                try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .allowBluetoothHFP])
                temporarilyConfigured = true
            } catch { return MeetingMicrophoneCatalogSnapshot(identities: [], defaultCoreAudioUID: nil) }
        }
        defer {
            if temporarilyConfigured {
                try? session.setCategory(savedCategory, mode: savedMode, options: savedOptions)
            }
        }
        let inputs = session.availableInputs ?? session.currentRoute.inputs
        return MeetingMicrophoneCatalogSnapshot(identities: inputs.map {
            MeetingMicrophoneIdentity(captureDeviceID: $0.uid, coreAudioUID: $0.uid,
                                      displayName: $0.portName)
        }, defaultCoreAudioUID: session.preferredInput?.uid ?? session.currentRoute.inputs.first?.uid)
    }

    @MainActor static func defaultMicrophone(preferredUID: String? = nil) async throws -> MeetingMicrophoneIdentity {
#if DEBUG
        if IOSMeetingDebugFileInput.isRequested { return IOSMeetingDebugFileInput.identity }
#endif
        let snapshot = await self.microphoneSnapshot()
        return try self.resolveDefaultMicrophone(in: snapshot, preferredUID: preferredUID)
    }

    /// A saved explicit input must not silently become the tablet microphone after disconnection.
    @MainActor static func resolveDefaultMicrophone(in snapshot: MeetingMicrophoneCatalogSnapshot,
                                                  preferredUID: String?) throws -> MeetingMicrophoneIdentity {
        if let preferredUID {
            guard let identity = snapshot.identities.first(where: { $0.captureDeviceID == preferredUID }) else {
                throw MeetingCaptureError.microphoneUnavailable
            }
            return identity
        }
        if let uid = snapshot.defaultCoreAudioUID,
           let identity = snapshot.identities.first(where: { $0.captureDeviceID == uid }) { return identity }
        guard let identity = snapshot.identities.first else { throw MeetingCaptureError.microphoneUnavailable }
        return identity
    }

    /// HFP couples headset input and output and has priority over A2DP. Enabling it for a
    /// different frozen input lets iOS replace that input while the engine starts. Select only
    /// the required input capability; A2DP remains available for presentation playback.
    nonisolated static func captureCategoryOptions(for selectedInputPort: AVAudioSession.Port) -> AVAudioSession.CategoryOptions {
        var options: AVAudioSession.CategoryOptions = [.mixWithOthers, .allowAirPlay, .defaultToSpeaker]
        options.insert(selectedInputPort == .bluetoothHFP ? .allowBluetoothHFP : .allowBluetoothA2DP)
        return options
    }

    private static func protectSessionDirectory(_ directory: URL) throws {
        // `.complete` would make new chunks unavailable while the screen is locked. This policy
        // permits an ongoing recording after first unlock and still enables OS data protection.
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                             ofItemAtPath: directory.path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableDirectory = directory
        try mutableDirectory.setResourceValues(values)
    }
}

/// The hardware behind the microphone runtime. Every call arrives on the runtime's control queue.
nonisolated protocol IOSMeetingAudioInput: AnyObject, Sendable {
    /// Posts the engine configuration notifications that belong to this input.
    var configurationSource: AnyObject { get }
    var isMicrophoneRouted: Bool { get }
    var isMicrophoneAvailable: Bool { get }
    /// True while audio runs from the selected microphone in the format capture started with.
    var isHealthy: Bool { get }
    /// Optional: what `start` does before sound can flow, done ahead so that `start` has less left.
    func prepare() throws
    /// Configures and activates the audio session and starts capture. Also restarts a suspended input.
    func start(onBuffer: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void) throws
    /// Stops capture and keeps the audio session configured.
    func suspend()
    /// Recreates the audio objects after the system restarted its audio services.
    func rebuild()
    /// Stops capture and returns the audio session to what it was before the first start.
    func shutdown() throws
}

nonisolated extension IOSMeetingAudioInput {
    func prepare() throws {}
}

/// Milliseconds from the beginning of one start to each of its steps, for one line of the log.
nonisolated struct IOSMeetingStartTiming {
    private let began = ContinuousClock.now
    private(set) var line = ""

    mutating func mark(_ step: String) {
        let elapsed = began.duration(to: .now).components
        let milliseconds = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
        line += (line.isEmpty ? "" : " ") + "\(step)Ms=\(milliseconds)"
    }
}

/// The recording ended because the microphone could not be started again.
nonisolated struct IOSMeetingCaptureStoppedError: LocalizedError {
    var errorDescription: String? {
        AppLocalization.text("Recording stopped because the microphone did not come back.")
    }
}

/// Shared microphone runtime, also used for explicit RAM-only voice enrollment.
///
/// A meeting survives a phone call, Siri, an alarm or a changed audio device: the runtime closes
/// admission, records the gap and starts the same microphone again. A hole in the microphone's own
/// timeline or a packet that cannot be recorded costs only that moment. Voice enrollment needs one
/// uninterrupted sample, so there every such event still ends capture.
final nonisolated class IOSMeetingMicrophoneRuntime: IOSMeetingCaptureRuntime, @unchecked Sendable {
    private struct OwnedInput: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
        let pts: CMTime
        let reservation: MeetingPCMIntakeGate.Reservation
    }

    private enum RecoveryEvent: Sendable {
        case signal(IOSMeetingCaptureSignal, source: ObjectIdentifier?)
        case restartDue(Int)
        case barrier(CheckedContinuation<Void, Never>)
    }

    /// The writer calls the same silence between two packets an unexpected gap.
    private static let countedHoleSeconds = 0.5

    private let input: any IOSMeetingAudioInput
    private let controlQueue = DispatchQueue(label: "com.fluidvoice.meeting.ios.control", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private let pcmQueue = DispatchQueue(label: "com.fluidvoice.meeting.ios.pcm", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private let gate: MeetingPCMIntakeGate
    private let producerGroup = DispatchGroup()
    private let lock = NSLock()
    // Both belong to the PCM queue: every restart begins a new native timeline and writer epoch.
    private var converter: MeetingCapturePCMConverter
    private var producerEpoch: UInt64 = 0
    // Both on pcmQueue. A restarted input is stamped by the host clock again, while earlier audio
    // advanced by its sample count; a fast microphone clock can leave the new start in the past.
    private var deliveredEnd: CMTime?
    private var epochShift: CMTime?
    private let trackID: MeetingAudioTrackID
    private let writer: MeetingAudioChunkWriter?
    private let eventHandler: @Sendable (MeetingCaptureEvent) -> Void
    private let liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?
    private let liveIntake: IOSMeetingLiveIntake
    // Pauses only when explicitly supplied by a deterministic producer/drain test.
    private let afterAdmission: (@Sendable () -> Void)?
    private let resumesAfterInterruption: Bool
    private let notifications: NotificationCenter
    private let sleep: @Sendable (Duration) async throws -> Void
    private var observers: [NSObjectProtocol] = []
    private var stopping = false
    private var suspended = false
    private var terminalFailure: Error?
    private var timingLoss = MeetingLiveAudioShedMeter.timingLoss()
    private var health = MeetingTrackHealth.waiting
    private var lastHealthTime = Date.distantPast
    // The recovery task alone reads and writes these; stop() reads them after joining it.
    private var recovery = IOSMeetingCaptureRecovery()
    private var restartGeneration = 0
    private var pendingRestart: Task<Void, Never>?
    private var recoveryEvents: AsyncStream<RecoveryEvent>.Continuation?
    private var recoveryTask: Task<Void, Never>?

    init(trackID: MeetingAudioTrackID, microphone: MeetingMicrophoneIdentity,
         writer: MeetingAudioChunkWriter?, memoryConsumer: (any MeetingMemoryAudioConsuming)?,
         eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void,
         liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?,
         afterAdmission: (@Sendable () -> Void)? = nil,
         resumesAfterInterruption: Bool = false,
         input: (any IOSMeetingAudioInput)? = nil,
         notifications: NotificationCenter = .default,
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) throws {
        self.trackID = trackID
        self.input = input ?? IOSMeetingSystemAudioInput(microphone: microphone)
        self.writer = writer
        self.eventHandler = eventHandler
        self.liveAudioHandler = liveAudioHandler
        self.afterAdmission = afterAdmission
        self.liveIntake = IOSMeetingLiveIntake(consumer: memoryConsumer, recordsToFile: writer != nil,
                                               trackID: trackID, eventHandler: eventHandler)
        self.resumesAfterInterruption = resumesAfterInterruption
        self.gate = MeetingPCMIntakeGate(closeOnRejection: !resumesAfterInterruption)
        self.notifications = notifications
        self.sleep = sleep
        self.converter = try MeetingCapturePCMConverter()
    }

    func start() async throws {
        if self.resumesAfterInterruption {
            let (events, continuation) = AsyncStream.makeStream(of: RecoveryEvent.self)
            self.recoveryEvents = continuation
            self.recoveryTask = Task { [weak self] in
                for await event in events { await self?.handle(event) }
            }
        }
        try await self.onControlQueue { [self] in
            try self.startInput()
            self.observeLifecycle()
        }
    }

    func stop() async throws {
        self.lock.withLock { self.stopping = true }
        await self.runOnControlQueue { [self] in
            for observer in self.observers { self.notifications.removeObserver(observer) }
            self.observers.removeAll()
        }
        // A restart already under way finishes before the input is released.
        self.recoveryEvents?.finish()
        await self.recoveryTask?.value
        self.pendingRestart?.cancel()
        let wasPaused = self.recovery.isPaused
        await self.runOnControlQueue { [self] in self.input.suspend() }
        await self.joinProducers()
        // Stop rejects new taps under the same lock as producer admission. A tap
        // already admitted may still need its reservation before it can copy PCM.
        self.gate.close()
        // Enqueued copies and the finite resampling tail must finish before model/file ownership
        // is released. No callback task outlives this join.
        await self.drainConverter()
        try await self.onControlQueue { [self] in
            do { try self.input.shutdown() }
            catch {
                // A call that still holds the audio session must not fail the recording it paused.
                guard wasPaused else { throw error }
                DebugLogger.shared.warning("audio_restore_failed_while_paused code=\((error as NSError).code)", source: "IOSMeetingCaptureEngine")
            }
            if let failure = self.lock.withLock({ self.terminalFailure }) { throw failure }
        }
    }

    func healthSnapshot() -> MeetingTrackHealth { self.lock.withLock { self.health } }

#if DEBUG
    // Inject synthetic native PCM without opening the microphone or activating a session.
    func acceptForTesting(_ buffer: AVAudioPCMBuffer, time: AVAudioTime) { self.accept(buffer, time: time) }
    var hasClosedAdmissionForTesting: Bool { self.lock.withLock { self.stopping } }
    /// Returns after every packet delivered before this call has been converted.
    func settlePCMForTesting() async {
        await withCheckedContinuation { continuation in self.pcmQueue.async { continuation.resume() } }
    }
    /// Returns after every signal posted before this call has been handled.
    func settleRecoveryForTesting() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            guard let events = self.recoveryEvents else { continuation.resume(); return }
            if case .terminated = events.yield(.barrier(continuation)) { continuation.resume() }
        }
    }
#endif

    private func startInput() throws {
        try self.input.start { [weak self] buffer, time in self?.accept(buffer, time: time) }
    }

    private func onControlQueue(_ body: @escaping @Sendable () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.controlQueue.async {
                do { try body(); continuation.resume() } catch { continuation.resume(throwing: error) }
            }
        }
    }

    private func runOnControlQueue(_ body: @escaping @Sendable () -> Void) async {
        await withCheckedContinuation { continuation in
            self.controlQueue.async { body(); continuation.resume() }
        }
    }

    private func joinProducers() async {
        await withCheckedContinuation { continuation in
            self.producerGroup.notify(queue: self.controlQueue) { continuation.resume() }
        }
    }

    private func drainConverter() async {
        await withCheckedContinuation { continuation in
            self.pcmQueue.async {
                self.drainConverterTail()
                continuation.resume()
            }
        }
    }

    private func drainConverterTail() {
        guard self.lock.withLock({ self.terminalFailure == nil }) else { return }
        do { if let tail = try self.converter.finish() { self.deliver(tail) } }
        catch { self.lose(frames: 0, sampleRate: 0, error: error, kind: .clockDiscontinuity) }
    }

    /// On the PCM queue. The next sample starts a new chunk at its own host time.
    private func startEpoch() {
        self.drainConverterTail()
        do {
            self.converter = try MeetingCapturePCMConverter()
            self.producerEpoch += 1
            self.epochShift = nil
        } catch { self.fail(error, kind: .clockDiscontinuity) }
    }

    /// A packet that cannot be recorded costs only itself: the next accepted one follows an explicit
    /// gap. More than two seconds in a row without a recorded packet end capture, so losses are
    /// counted in packet order on the PCM queue; only an overflow of that queue is counted at once.
    private func lose(frames: Int, sampleRate: Double, error: Error, kind: MeetingInterruptionKind) {
        guard self.resumesAfterInterruption else { self.fail(error, kind: kind); return }
        let step = self.lock.withLock {
            self.terminalFailure == nil ? self.timingLoss.shedUntimed(frames: frames, sampleRate: sampleRate) : nil
        }
        guard let step else { return }
        if case .exhausted = step { self.fail(error, kind: kind); return }
        guard step == .started else { return }
        DebugLogger.shared.warning("capture_packet_lost sessionTrack=\(self.trackID) interruption=\(kind.rawValue) errorType=\(String(reflecting: type(of: error)))", source: "IOSMeetingCaptureEngine")
        self.reportSkippedInput()
    }

    /// On the PCM queue. The system can stop sending sound for a moment without any notification.
    /// A clock that moved back or a new format leaves no hole.
    private func reportHole(before start: CMTime) {
        guard let end = self.deliveredEnd else { return }
        let seconds = CMTimeGetSeconds(CMTimeSubtract(start, end))
        guard seconds > 0.02 else { return }
        DebugLogger.shared.warning("capture_timeline_hole sessionTrack=\(self.trackID) seconds=\(String(format: "%.3f", seconds))", source: "IOSMeetingCaptureEngine")
        if seconds >= Self.countedHoleSeconds { self.reportSkippedInput() }
    }

    private func reportSkippedInput() {
        self.writer?.recordSkippedInput()
        self.eventHandler(.interrupted(kind: .transcriptCoverageIncomplete, trackID: self.trackID,
            detail: AppLocalization.text("A moment of microphone audio was skipped. Recording continues.")))
    }

    private func handle(_ event: RecoveryEvent) async {
        if case let .barrier(continuation) = event { continuation.resume(); return }
        guard self.lock.withLock({ !self.stopping && self.terminalFailure == nil }) else { return }
        switch event {
        case let .signal(signal, source):
            if signal == .configurationChanged, let source,
               source != ObjectIdentifier(self.input.configurationSource) { return }
            var healthy = false, available = false
            self.controlQueue.sync { healthy = self.input.isHealthy; available = self.input.isMicrophoneAvailable }
            await self.perform(self.recovery.receive(signal, isInputHealthy: healthy, isMicrophoneAvailable: available))
        case let .restartDue(generation):
            guard generation == self.restartGeneration else { return }
            await self.restartInput()
        case .barrier: break
        }
    }

    private func perform(_ actions: [IOSMeetingCaptureRecovery.Action]) async {
        for action in actions {
            switch action {
            case .pause: await self.pauseCapture()
            case .cancelRestart: self.cancelRestart()
            case .rebuildInput: await self.runOnControlQueue { [self] in self.input.rebuild() }
            case let .restart(delay):
                self.cancelRestart()
                guard delay > .zero else { await self.restartInput(); continue }
                let generation = self.restartGeneration
                let sleep = self.sleep
                let events = self.recoveryEvents
                self.pendingRestart = Task {
                    do { try await sleep(delay) } catch { return }
                    events?.yield(.restartDue(generation))
                }
            case .giveUp:
                var available = false
                self.controlQueue.sync { available = self.input.isMicrophoneAvailable }
                self.fail(IOSMeetingCaptureStoppedError(), kind: available ? .sourceLost : .microphoneDisconnected)
            }
        }
    }

    private func cancelRestart() {
        self.restartGeneration += 1
        self.pendingRestart?.cancel()
        self.pendingRestart = nil
    }

    /// Closes admission, keeps everything already captured and leaves an explicit boundary: the
    /// next samples start a new chunk in a new writer epoch at their own host time.
    private func pauseCapture() async {
        self.lock.withLock { self.suspended = true }
        await self.runOnControlQueue { [self] in self.input.suspend() }
        await self.joinProducers()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.pcmQueue.async {
                self.startEpoch()
                continuation.resume()
            }
        }
        _ = await self.writer?.beginSplice()
        let health: MeetingTrackHealth? = self.lock.withLock {
            guard self.terminalFailure == nil else { return nil }
            self.health.status = .waiting
            self.health.level = 0
            return self.health
        }
        guard let health else { return }
        DebugLogger.shared.warning("capture_paused sessionTrack=\(self.trackID)", source: "IOSMeetingCaptureEngine")
        self.eventHandler(.trackHealth(trackID: self.trackID, health: health))
        self.eventHandler(.interrupted(kind: .sourceLost, trackID: self.trackID,
            detail: AppLocalization.text("Recording is paused because the system took the microphone.")))
    }

    private func restartInput() async {
        guard self.lock.withLock({ !self.stopping && self.terminalFailure == nil }) else { return }
        // Admission opens only after a successful start: a failed one may already have run the
        // engine, possibly on another microphone, and nothing of that belongs in the recording.
        do {
            try await self.onControlQueue { [self] in try self.startInput() }
            self.lock.withLock { self.suspended = false }
        } catch {
            await self.runOnControlQueue { [self] in self.input.suspend() }
            DebugLogger.shared.warning("capture_restart_failed sessionTrack=\(self.trackID) code=\((error as NSError).code)", source: "IOSMeetingCaptureEngine")
            await self.perform(self.recovery.restartFailed())
            return
        }
        self.recovery.restartSucceeded()
        DebugLogger.shared.info("capture_resumed sessionTrack=\(self.trackID)", source: "IOSMeetingCaptureEngine")
        self.eventHandler(.interrupted(kind: .sourceRecovered, trackID: self.trackID,
            detail: AppLocalization.text("Recording resumed after the pause.")))
    }

    private func accept(_ buffer: AVAudioPCMBuffer, time: AVAudioTime) {
        let admitted = self.lock.withLock {
            guard !self.stopping, !self.suspended else { return false }
            self.producerGroup.enter()
            return true
        }
        guard admitted else { return }
        defer { self.producerGroup.leave() }
        self.afterAdmission?()
        let frames = Int(buffer.frameLength), sampleRate = buffer.format.sampleRate
        guard let reservation = self.gate.reserve(frames: frames,
                                                   channels: Int(buffer.format.channelCount), sampleRate: sampleRate) else {
            self.lose(frames: frames, sampleRate: sampleRate,
                error: MeetingCapturePCMError.conversionFailed(AppLocalization.text("The bounded microphone queue is full.")), kind: .writerBackpressure)
            self.pcmQueue.async { self.startEpoch() }
            return
        }
        do {
            guard time.isHostTimeValid else { throw MeetingCapturePCMError.invalidPresentationTime }
            let copy = try MeetingCapturePCMConverter.ownedMonoCopy(of: buffer)
            let pts = CMTime(seconds: AVAudioTime.seconds(forHostTime: time.hostTime), preferredTimescale: 1_000_000_000)
            let input = OwnedInput(buffer: copy, pts: pts, reservation: reservation)
            self.pcmQueue.async {
                defer { self.gate.release(input.reservation) }
                guard self.lock.withLock({ self.terminalFailure == nil }) else { return }
                do {
                    let converted: CMSampleBuffer?
                    do { converted = try self.convert(input) }
                    catch MeetingCapturePCMError.timelineDiscontinuity where self.resumesAfterInterruption {
                        // This packet is sound; the audio before it is missing.
                        let start = CMTimeAdd(input.pts, self.epochShift ?? .zero)
                        self.startEpoch()
                        self.reportHole(before: start)
                        converted = try self.convert(input)
                    }
                    guard let converted else { return }
                    if self.deliver(converted) { _ = self.lock.withLock { self.timingLoss.resume() } } else { self.startEpoch() }
                } catch {
                    self.lose(frames: frames, sampleRate: sampleRate, error: error, kind: .clockDiscontinuity)
                    self.startEpoch()
                }
            }
        } catch {
            self.gate.release(reservation)
            self.pcmQueue.async {
                self.lose(frames: frames, sampleRate: sampleRate, error: error, kind: .clockDiscontinuity)
                self.startEpoch()
            }
        }
    }

    private func convert(_ input: OwnedInput) throws -> CMSampleBuffer? {
        // One shift for the whole epoch keeps the native timestamps contiguous.
        let shift = self.epochShift ?? self.deliveredEnd.map { CMTimeMaximum(.zero, CMTimeSubtract($0, input.pts)) } ?? .zero
        self.epochShift = shift
        return try self.converter.convert(input.buffer, presentationTime: CMTimeAdd(input.pts, shift))
    }

    /// Returns whether the recording took the sample.
    @discardableResult
    private func deliver(_ sample: CMSampleBuffer) -> Bool {
        self.deliveredEnd = CMTimeAdd(CMSampleBufferGetPresentationTimeStamp(sample),
                                      CMTime(value: CMTimeValue(CMSampleBufferGetNumSamples(sample)), timescale: 16_000))
        if let writer, !writer.enqueue(sample, producerEpoch: self.producerEpoch) {
            self.lose(frames: CMSampleBufferGetNumSamples(sample), sampleRate: MeetingCapturePCMConverter.sampleRate,
                error: MeetingCaptureError.writerFailed(AppLocalization.text("The bounded audio writer rejected microphone PCM.")), kind: .writerBackpressure)
            return false
        }
        let liveRecognitionTookSample: Bool
        do { liveRecognitionTookSample = try self.liveIntake.admit(sample) } catch {
            self.fail(error, kind: .writerBackpressure)
            return false
        }
        // Tee only after the selected sink accepted this PCM. The coordinator uses this for
        // scalar capture progress in strict mode, without starting a second recognizer.
        // A packet that live recognition shed is the same as on macOS: source activity must
        // not see it, or pending speech would wait for text that will never arrive. The
        // microphone itself is healthy, so the health below still advances.
        if liveRecognitionTookSample { self.liveAudioHandler?(.microphone, sample) }
        let now = Date()
        let snapshot: MeetingTrackHealth? = self.lock.withLock {
            self.health.status = .healthy
            self.health.lastSampleAt = now
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            self.health.lastPresentationTime = MeetingMediaTime(value: pts.value, timescale: pts.timescale)
            if let buffer = MeetingLiveSampleCopy.copy(sample)?.buffer, let samples = buffer.floatChannelData?[0] {
                var peak: Float = 0
                for index in 0..<Int(buffer.frameLength) { peak = max(peak, abs(samples[index])) }
                self.health.level = min(1, peak)
            }
            guard now.timeIntervalSince(self.lastHealthTime) >= 0.1 else { return nil }
            self.lastHealthTime = now
            return self.health
        }
        if let snapshot { self.eventHandler(.trackHealth(trackID: self.trackID, health: snapshot)) }
        return true
    }

    private func observeLifecycle() {
        self.observers = IOSMeetingCaptureSignal.notificationNames.map { name in
            self.notifications.addObserver(forName: name, object: nil, queue: nil) { [weak self] notification in
                guard let self, !self.lock.withLock({ self.stopping }),
                      let signal = IOSMeetingCaptureSignal(notification) else { return }
                let source = notification.object.map { ObjectIdentifier($0 as AnyObject) }
                if let events = self.recoveryEvents {
                    events.yield(.signal(signal, source: source))
                } else {
                    self.endCapture(on: signal, source: source)
                }
            }
        }
    }

    /// Without recovery, every event that would silence or change the microphone is final.
    private func endCapture(on signal: IOSMeetingCaptureSignal, source: ObjectIdentifier?) {
        switch signal {
        case .interruptionBegan:
            self.fail(MeetingCaptureError.captureStartFailed(AppLocalization.text("The audio session was interrupted by the operating system.")), kind: .sourceLost)
        case .routeChanged:
            guard !self.input.isMicrophoneRouted else { return }
            self.fail(MeetingCaptureError.microphoneUnavailable, kind: .microphoneDisconnected)
        case .configurationChanged, .mediaServicesLost, .mediaServicesReset:
            if signal == .configurationChanged, let source,
               source != ObjectIdentifier(self.input.configurationSource) { return }
            self.fail(MeetingCaptureError.captureStartFailed(AppLocalization.text("The microphone audio configuration changed.")), kind: .sourceLost)
        case .interruptionEnded, .applicationBecameActive, .applicationEnteredBackground: return
        }
    }

    private func fail(_ error: Error, kind: MeetingInterruptionKind) {
        let first = self.lock.withLock {
            guard self.terminalFailure == nil else { return false }
            self.terminalFailure = error
            self.health.status = .unavailable
            self.health.detail = error.localizedDescription
            return true
        }
        self.gate.close()
        guard first else { return }
        DebugLogger.shared.error("capture_stopped sessionTrack=\(self.trackID) interruption=\(kind.rawValue) errorType=\(String(reflecting: type(of: error)))", source: "IOSMeetingCaptureEngine")
        self.eventHandler(.interrupted(kind: kind, trackID: self.trackID, detail: error.localizedDescription))
        self.eventHandler(.interrupted(kind: .captureStoppedUnexpectedly, trackID: self.trackID, detail: error.localizedDescription))
    }
}

/// Live recognition's admission of one PCM packet, shared by the microphone and the DEBUG file
/// runtimes. Live recognition reads the recording; it does not own it. When it rejects PCM for
/// good (a shed episode past its limit, or a format error) while the same PCM goes to a file,
/// only the live text ends, as on macOS: the deferral is reported once, later packets skip live
/// recognition and source activity, and Stop takes one pass over the saved audio. Without a
/// file no other copy of that audio exists, so the rejection stays terminal for the recording.
final nonisolated class IOSMeetingLiveIntake: @unchecked Sendable {
    private let consumer: (any MeetingMemoryAudioConsuming)?
    private let recordsToFile: Bool
    private let trackID: MeetingAudioTrackID
    private let eventHandler: @Sendable (MeetingCaptureEvent) -> Void
    private let lock = NSLock()
    private var deferred = false

    init(consumer: (any MeetingMemoryAudioConsuming)?, recordsToFile: Bool, trackID: MeetingAudioTrackID,
         eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void) {
        self.consumer = consumer
        self.recordsToFile = recordsToFile
        self.trackID = trackID
        self.eventHandler = eventHandler
    }

    /// Whether live recognition took the packet, so the live tee may see it. Throws only for a
    /// rejection that must end the recording.
    func admit(_ sample: CMSampleBuffer) throws -> Bool {
        guard let consumer else { return true }
        guard !self.lock.withLock({ self.deferred }) else { return false }
        switch consumer.admit(sample) {
        case .accepted: return true
        case .shed: return false
        case .rejected:
            let error = consumer.rejectionReason.map(MeetingCapturePCMError.transcriptionRejected) ?? .transcriptionStopped
            guard self.recordsToFile else { throw error }
            let first = self.lock.withLock { () -> Bool in
                defer { self.deferred = true }
                return !self.deferred
            }
            if first {
                DebugLogger.shared.warning("live_transcription_deferred sessionTrack=\(self.trackID) errorType=\(String(reflecting: type(of: error)))", source: "IOSMeetingCaptureEngine")
                self.eventHandler(.interrupted(kind: .liveTranscriptionDeferred, trackID: self.trackID,
                    detail: AppLocalization.text("Audio recording continues. Live transcription will be retried later.")))
            }
            return false
        }
    }
}

/// AVAudioEngine capture from one frozen microphone.
final nonisolated class IOSMeetingSystemAudioInput: IOSMeetingAudioInput, @unchecked Sendable {
    private var engine = AVAudioEngine()
    private let microphone: MeetingMicrophoneIdentity
    private var savedCategory: AVAudioSession.Category?
    private var savedMode: AVAudioSession.Mode?
    private var savedOptions: AVAudioSession.CategoryOptions?
    private var savedPreferredInput: AVAudioSessionPortDescription?
    private var savedPreferredSampleRate: Double?
    private var savedPreferredIOBufferDuration: TimeInterval?
    private var savedSession = false
    private var configuredSession = false
    private var installedTap = false
    private var tapFormat: AVAudioFormat?
    /// The route an engine was prepared for. Its node keeps that route's format.
    private var preparedRoute: String?
    /// The tap can be in place before anyone takes its sound, so what takes it is set apart.
    private let bufferLock = NSLock()
    private var onBuffer: (@Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void)?

    init(microphone: MeetingMicrophoneIdentity) {
        self.microphone = microphone
    }

    var configurationSource: AnyObject { self.engine }

    var isMicrophoneRouted: Bool {
        AVAudioSession.sharedInstance().currentRoute.inputs.contains { $0.uid == self.microphone.captureDeviceID }
    }

    var isMicrophoneAvailable: Bool {
        self.isMicrophoneRouted || (AVAudioSession.sharedInstance().availableInputs ?? [])
            .contains { $0.uid == self.microphone.captureDeviceID }
    }

    var isHealthy: Bool {
        guard self.engine.isRunning, self.isMicrophoneRouted else { return false }
        return self.tapFormat == self.engine.inputNode.outputFormat(forBus: 0)
    }

    func prepare() throws {
        var timing = IOSMeetingStartTiming()
        let (inputNode, format) = try self.configure(&timing)
        self.installTap(on: inputNode, format: format)
        self.engine.prepare()
        self.preparedRoute = Self.route()
        timing.mark("engine")
        DebugLogger.shared.info("microphone_prepare_timing \(timing.line)", source: "IOSMeetingCaptureEngine")
    }

    private static func route() -> String {
        let session = AVAudioSession.sharedInstance()
        return "\(session.currentRoute.inputs.first?.uid ?? "") \(session.sampleRate) \(session.inputNumberOfChannels)"
    }

    /// Everything before sound can flow. Repeating it for a session already set up costs little.
    private func configure(_ timing: inout IOSMeetingStartTiming) throws -> (AVAudioInputNode, AVAudioFormat) {
        let audioSession = AVAudioSession.sharedInstance()
        // Only the first start sees the settings that shutdown() must restore.
        if !self.savedSession {
            self.savedCategory = audioSession.category
            self.savedMode = audioSession.mode
            self.savedOptions = audioSession.categoryOptions
            self.savedPreferredInput = audioSession.preferredInput
            self.savedPreferredSampleRate = audioSession.preferredSampleRate
            self.savedPreferredIOBufferDuration = audioSession.preferredIOBufferDuration
            self.savedSession = true
        }
        // Default mode avoids voice-chat processing that would alter in-room speech.
        // Mixing keeps other apps' presentation playback eligible; actual routing and
        // interruption behavior must still be verified on each physical device.
        var selectedInput = audioSession.availableInputs?.first(where: { $0.uid == self.microphone.captureDeviceID })
        if selectedInput == nil {
            // A saved HFP input can be hidden by a playback-only category. Enumerate
            // without activation, then require the exact requested UID before routing.
            try audioSession.setCategory(.playAndRecord, mode: .default,
                                         options: [.mixWithOthers, .allowBluetoothHFP])
            self.configuredSession = true
            selectedInput = audioSession.availableInputs?.first(where: { $0.uid == self.microphone.captureDeviceID })
        }
        guard let selectedInput else { throw MeetingCaptureError.microphoneUnavailable }
        // Changing the category takes tens of milliseconds or more: once it already fits, it is left.
        let options = IOSMeetingCaptureEngine.captureCategoryOptions(for: selectedInput.portType)
        if audioSession.category != .playAndRecord || audioSession.mode != .default || audioSession.categoryOptions != options {
            try audioSession.setCategory(.playAndRecord, mode: .default, options: options)
        }
        self.configuredSession = true
        timing.mark("category")
        try audioSession.setPreferredSampleRate(48_000)
        try audioSession.setPreferredIOBufferDuration(0.02)
        try audioSession.setActive(true)
        timing.mark("active")
        guard let input = audioSession.availableInputs?.first(where: { $0.uid == self.microphone.captureDeviceID }) else {
            throw MeetingCaptureError.microphoneUnavailable
        }
        try audioSession.setPreferredInput(input)
        guard audioSession.currentRoute.inputs.contains(where: { $0.uid == input.uid }) else {
            throw MeetingCaptureError.microphoneUnavailable
        }
        // A tap with a stale format raises: a route that changed since preparing gets a new engine.
        if let preparedRoute, preparedRoute != Self.route() { self.rebuild() }
        self.preparedRoute = nil
        let inputNode = self.engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw MeetingCaptureError.unsupportedAudioFormat }
        return (inputNode, format)
    }

    func start(onBuffer: @escaping @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void) throws {
        var timing = IOSMeetingStartTiming()
        let (inputNode, format) = try self.configure(&timing)
        self.bufferLock.withLock { self.onBuffer = onBuffer }
        self.installTap(on: inputNode, format: format)
        timing.mark("route")
        self.engine.prepare()
        try self.engine.start()
        timing.mark("engine")
        DebugLogger.shared.info("microphone_start_timing \(timing.line)", source: "IOSMeetingCaptureEngine")
        guard self.isMicrophoneRouted else { throw MeetingCaptureError.microphoneUnavailable }
    }

    private func installTap(on inputNode: AVAudioInputNode, format: AVAudioFormat) {
        if self.installedTap {
            guard self.tapFormat != format else { return }
            inputNode.removeTap(onBus: 0)
        }
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, time in
            guard let self else { return }
            self.bufferLock.withLock { self.onBuffer }?(buffer, time)
        }
        self.installedTap = true
        self.tapFormat = format
    }

    func suspend() {
        self.engine.stop()
        if self.installedTap { self.engine.inputNode.removeTap(onBus: 0); self.installedTap = false }
        self.engine.reset()
    }

    func rebuild() {
        self.installedTap = false
        self.engine = AVAudioEngine()
    }

    func shutdown() throws {
        self.suspend()
        guard self.configuredSession else { return }
        let session = AVAudioSession.sharedInstance()
        var restorationFailure: Error?
        func restore(_ stage: String, _ operation: () throws -> Void) {
            do { try operation() } catch {
                restorationFailure = restorationFailure ?? error
                DebugLogger.shared.warning("audio_restore_failed stage=\(stage) code=\((error as NSError).code)", source: "IOSMeetingCaptureEngine")
            }
        }
        // Attempt every restoration even when one setter fails. The engine/tap
        // are already stopped, so restoring a vanished input to automatic is safe.
        // Deactivate before preference changes can start a hardware route change.
        restore("deactivate") { try session.setActive(false, options: .notifyOthersOnDeactivation) }
        let priorInput = self.savedPreferredInput.flatMap { prior in
            session.availableInputs?.first(where: { $0.uid == prior.uid })
        }
        restore("preferred_input") { try session.setPreferredInput(priorInput) }
        if let rate = self.savedPreferredSampleRate, rate > 0 {
            restore("sample_rate") { try session.setPreferredSampleRate(rate) }
        }
        if let duration = self.savedPreferredIOBufferDuration, duration > 0 {
            restore("buffer_duration") { try session.setPreferredIOBufferDuration(duration) }
        }
        if let category = self.savedCategory, let mode = self.savedMode, let options = self.savedOptions {
            restore("category") { try session.setCategory(category, mode: mode, options: options) }
        }
        self.configuredSession = false
        if let restorationFailure { throw restorationFailure }
    }
}
#endif
