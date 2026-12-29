import Combine
import CoreGraphics
import Foundation

nonisolated enum MeetingVideoStatus: Equatable {
    /// No meeting is recorded, or its video is switched off in the settings.
    case off
    /// Also while the window is minimized or the meeting is paused.
    case recording
    case unavailable(MeetingVideoAbsence)

    /// There is a video, or it can still begin in this meeting.
    var canBeTurnedOff: Bool {
        switch self {
        case .recording, .unavailable(.windowNotFound), .unavailable(.accessibilityDenied), .unavailable(.failed): true
        case .off, .unavailable: false
        }
    }
}

/// Follows the recorded meeting and gives it a video of the call's window, or of what is shared instead of it. Its sound never waits for this and never fails with it.
@MainActor
final class MeetingVideoRecorder: ObservableObject, PrivateProfileTransitionParticipant {
    typealias FindDirectory = @MainActor (MeetingSession) async throws -> URL?
    typealias MakeObservation = @MainActor (
        MeetingApplicationIdentity?,
        @escaping @MainActor (MeetingVideoWindowStatus) -> Void
    ) -> MeetingVideoWindowObservation

    static let shared = MeetingVideoRecorder()
    /// How long a change of the profile waits for a video that hangs.
    static let longestClosing = 5.0

    @Published private(set) var status = MeetingVideoStatus.off
    private(set) var recovery: Task<Void, Never>?

    private let isEnabled: @MainActor () -> Bool
    private let hasScreenAccess: @MainActor () -> Bool
    private let findDirectory: FindDirectory
    private let makeObservation: MakeObservation
    private let sources: MeetingVideoSources

    private var meetingID: MeetingSessionID?
    private var recoveredID: MeetingSessionID?
    private var observation: MeetingVideoWindowObservation?
    private var writer: MeetingVideoWriter?
    /// Also those of earlier meetings, until their files are closed.
    private var writers: [MeetingVideoWriter] = []
    private(set) var subscriptions: Set<AnyCancellable> = []

    init(
        isEnabled: @escaping @MainActor () -> Bool = { SettingsStore.shared.meetingVideoEnabled },
        hasScreenAccess: @escaping @MainActor () -> Bool = { CGPreflightScreenCaptureAccess() },
        findDirectory: @escaping FindDirectory = { try await MeetingVideoRecorder.storedDirectory(of: $0) },
        makeObservation: @escaping MakeObservation = { MeetingVideoWindowObservation(application: $0, onChange: $1) },
        sources: MeetingVideoSources = .init()
    ) {
        self.isEnabled = isEnabled
        self.hasScreenAccess = hasScreenAccess
        self.findDirectory = findDirectory
        self.makeObservation = makeObservation
        self.sources = sources
    }

    static func storedDirectory(of session: MeetingSession, in store: (any MeetingSessionStoring)? = nil) async throws -> URL? {
        let store = store ?? MeetingSessionStore.shared
        guard let owner = session.profileOwnership else { return try await store.existingSessionDirectory(for: session.id) }
        return try await store.existingSessionDirectory(for: session.id, expectedOwnership: owner)
    }

    static func isProtected(encrypted: Bool?, storage: MeetingAudioStorageMode?, redacted: Bool?) -> Bool {
        encrypted == true || storage == .memoryOnly || redacted == true
    }

    func observe(_ coordinator: MeetingSessionCoordinator, profiles: PrivateProfileService? = nil) {
        (profiles ?? .shared).register(self)
        // Both without a hop to another turn: a pause counts from the moment it is asked for.
        self.subscriptions = [
            coordinator.$state.sink { [weak self, weak coordinator] state in
                guard let coordinator else { return }
                self?.stateChanged(state, session: coordinator.activeSession, isPaused: coordinator.isPauseRequested)
            },
            coordinator.$isPauseRequested.removeDuplicates().dropFirst().sink { [weak self] isPaused in
                self?.pauseChanged(isPaused)
            },
        ]
    }

    func turnOff() {
        guard self.status.canBeTurnedOff else { return }
        self.stopVideo()
        self.show(.unavailable(.turnedOff))
    }

    /// The file belongs to the profile that is left, so it is closed first. A video that hangs is given up.
    /// The meeting itself can go on after this, without its video.
    func prepareForPrivateProfileTransition() async throws {
        self.turnOff()
        let writers = self.writers
        self.writers = []
        let closing = writers.map { writer in Task { await writer.waitUntilClosed(atMost: Self.longestClosing) } }
        for task in closing { await task.value }
    }

    func pauseChanged(_ isPaused: Bool) { self.writer?.setPaused(isPaused) }

    func stateChanged(_ state: MeetingCoordinatorState, session: MeetingSession?, isPaused: Bool) {
        switch state {
        case let .recording(id), let .recordingDegraded(id):
            guard self.meetingID != id, let session, session.id == id else { return }
            self.end()
            self.meetingID = id
            self.begin(session, isPaused: isPaused)
        case .preparing:
            break
        case let .interrupted(id):
            self.end()
            if let session, session.id == id { self.recover(session) }
        case .idle, .stopping, .processing, .completed, .failed:
            self.end()
        }
    }

    private func begin(_ session: MeetingSession, isPaused: Bool) {
        guard self.isEnabled() else { return }
        // The meeting itself is asked: a policy can protect it whatever the settings say.
        guard !Self.isProtected(encrypted: session.requiresEncryptedPersistence, storage: session.audioStorageMode, redacted: session.piiRedactionEnabled) else {
            return self.show(.unavailable(.protectedMeeting))
        }
        guard session.mode.capturesComputerAudio else { return self.show(.unavailable(.noComputerAudio)) }
        guard self.hasScreenAccess() else { return self.show(.unavailable(.screenAccessDenied)) }
        self.show(.unavailable(.windowNotFound))
        // Nil would mean the sound of all programs, and any call would do.
        guard session.capturedApplication != nil || session.effectiveApplicationAudioScope == .systemAudio else { return }

        let application = session.capturedApplication
        let writer = MeetingVideoWriter(sources: self.sources, isPaused: isPaused) { [weak self] writer, status in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.receive(status, from: writer, application: application) }
            }
        }
        self.writer = writer
        self.writers.append(writer)
        Task {
            var directory: URL?
            do { directory = try await self.findDirectory(session) } catch { Self.logFailure("directory", error) }
            writer.begin(in: directory)
        }
    }

    private func receive(_ status: MeetingVideoWriter.Status, from writer: MeetingVideoWriter, application: MeetingApplicationIdentity?) {
        if status.isClosed { self.writers.removeAll { $0 === writer } }
        guard self.writer === writer else { return }
        self.show(status.absence.map(MeetingVideoStatus.unavailable) ?? .recording)
        if status.isOver {
            self.stopVideo()
        } else if self.observation == nil {
            let observation = self.makeObservation(application) { [weak writer] status in
                switch status {
                case let .source(source): writer?.show(source)
                case .waiting: writer?.show(nil)
                case .accessibilityDenied: writer?.show(nil, absence: .accessibilityDenied)
                }
            }
            self.observation = observation
            observation.start()
        }
    }

    private func stopVideo() {
        self.observation?.stop()
        self.observation = nil
        self.writer?.finish()
        self.writer = nil
    }

    private func end() {
        self.stopVideo()
        self.meetingID = nil
        self.show(.off)
    }

    /// The file of a process that ended has no index. One that is still being closed is left alone.
    private func recover(_ session: MeetingSession) {
        guard self.recoveredID != session.id else { return }
        self.recoveredID = session.id
        self.recovery = Task(priority: .utility) { [findDirectory] in
            do {
                guard let directory = try await findDirectory(session) else { return }
                try await Task.detached(priority: .utility) { try MeetingVideoFile.recover(sessionDirectory: directory) }.value
            } catch {
                Self.logFailure("recovery", error)
            }
        }
    }

    private func show(_ status: MeetingVideoStatus) {
        guard self.status != status else { return }
        self.status = status
        let absence = if case let .unavailable(absence) = status { absence.rawValue } else { "none" }
        DebugLogger.shared.info("Meeting video recording=\(status == .recording) absence=\(absence)", source: "MeetingVideo")
    }

    private static func logFailure(_ area: String, _ error: any Error) {
        DebugLogger.shared.warning("Meeting video failure area=\(area) code=\((error as NSError).code)", source: "MeetingVideo")
    }
}
