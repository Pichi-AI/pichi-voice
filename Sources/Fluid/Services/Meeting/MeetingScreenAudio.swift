#if os(macOS)
import CoreMedia
import Darwin
import Foundation

/// Screen-only recording borrows the meeting runtimes and writer without starting
/// recognition, call observation or a second meeting session.
actor MeetingScreenAudio {
    typealias Factory = @Sendable (
        MeetingApplicationAudioSource?, MeetingMicrophoneIdentity?,
        [MeetingAudioTrackKind: MeetingAudioChunkWriter],
        @escaping @Sendable (MeetingCaptureEvent) -> Void
    ) async throws -> any MeetingCaptureRuntime

    private let permission: @Sendable () async throws -> Void
    private let factory: Factory
    private var startup: Task<Void, Error>?
    private var finishing: Task<[MeetingAudioTrack], Never>?
    private var runtime: (any MeetingCaptureRuntime)?
    private var writers: [MeetingAudioChunkWriter] = []
    private var active = false

    init(
        permission: @escaping @Sendable () async throws -> Void = {
            try await MeetingCaptureEngine.requestMicrophonePermissionIfNeeded()
        },
        factory: @escaping Factory = { source, microphone, writers, event in
            try await MeetingCaptureEngine.screenAudioRuntime(
                source: source, microphone: microphone, writers: writers, event: event
            )
        }
    ) {
        self.permission = permission
        self.factory = factory
    }

    func start(directory: URL, source: MeetingApplicationAudioSource?,
               microphone: MeetingMicrophoneIdentity?, origin: CMTime) async throws {
        try Task.checkCancellation()
        guard !self.active, self.finishing == nil else { throw MeetingCaptureError.captureAlreadyActive }
        self.active = true
        let task = Task {
            try await self.prepare(directory: directory, source: source, microphone: microphone, origin: origin)
        }
        self.startup = task
        do {
            try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            guard self.finishing == nil else { throw CancellationError() }
            try Task.checkCancellation()
        } catch {
            _ = try? await self.stop()
            throw error
        }
    }

    private func prepare(directory: URL, source: MeetingApplicationAudioSource?,
                         microphone: MeetingMicrophoneIdentity?, origin: CMTime) async throws {
        guard source != nil || microphone != nil else { return }
        guard origin.isNumeric, origin.seconds >= 0 else { throw MeetingRecordingClock.Failure.invalidTimebase }
        if microphone != nil { try await self.permission() }
        try Task.checkCancellation()
        var ratio = mach_timebase_info_data_t()
        mach_timebase_info(&ratio)
        let timebase = MeetingTimebaseMetadata(
            startedHostTime: CMClockConvertHostTimeToSystemUnits(origin),
            machTimebaseNumerator: ratio.numer, machTimebaseDenominator: ratio.denom,
            firstPresentationTime: nil, recordingTimePolicy: .hostMonotonicV1
        )
        let clock = try MeetingRecordingClock(timebase: timebase)
        let tracks = MeetingCaptureEngine.audioTracks(timebase: timebase, audioSource: source, microphone: microphone)
        let event: @Sendable (MeetingCaptureEvent) -> Void = { _ in }
        var byKind = [MeetingAudioTrackKind: MeetingAudioChunkWriter]()
        for track in tracks {
            let writer = try MeetingAudioChunkWriter(
                track: track, sessionDirectory: directory, chunkDuration: MeetingCaptureConfiguration.defaultChunkDuration,
                eventHandler: event, clockContext: clock.source(track.id)
            )
            self.writers.append(writer)
            byKind[track.kind] = writer
        }
        let capture = try await self.factory(source, microphone, byKind, event)
        self.runtime = capture
        try Task.checkCancellation()
        try await capture.start()
        try Task.checkCancellation()
    }

    func stop() async throws -> [MeetingAudioTrack] {
        if let finishing { return await finishing.value }
        guard self.active else { return [] }
        let task = Task { () -> [MeetingAudioTrack] in
            self.startup?.cancel()
            _ = await self.startup?.result
            self.startup = nil
            // Preserve completed chunks even when the source is no longer available.
            try? await self.runtime?.stop()
            self.runtime = nil
            var tracks: [MeetingAudioTrack] = []
            for writer in self.writers { tracks.append(await writer.stop()) }
            self.writers.removeAll()
            self.active = false
            return tracks
        }
        self.finishing = task
        return await task.value
    }
}
#endif
