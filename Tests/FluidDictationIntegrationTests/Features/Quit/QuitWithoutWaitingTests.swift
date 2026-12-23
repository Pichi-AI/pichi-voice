import AppKit
import AVFoundation
import CoreMedia
@testable import FluidVoice_Debug
import Foundation
import XCTest

#if DEBUG
/// A quit used to wait for its steps one after another, up to 12 seconds in all. One that never returned took the whole
/// time, and the speech model behind it stayed loaded, so the C++ destructors of ggml aborted the app.
@MainActor
final class QuitWithoutWaitingTests: XCTestCase {
    private var previousModel: SettingsStore.SpeechModel?

    override func setUp() async throws {
        try await super.setUp()
        self.previousModel = SettingsStore.shared.selectedSpeechModel
        SettingsStore.shared.selectedSpeechModel = .whisperTiny
    }

    override func tearDown() async throws {
        if let previousModel { SettingsStore.shared.selectedSpeechModel = previousModel }
        try await super.tearDown()
    }

    func testAStuckStepHoldsNeitherTheQuitNorTheSpeechModel() async throws {
        let asr = self.speechService()
        let transport = StuckTransport()
        let services = try AppServices.forQuitTests(asr: asr, meetings: nil, account: self.account(transport))
        // The real provider of GGUF models, as the service itself creates it. It owns the loaded model.
        asr.checkIfModelsExist()
        weak var provider = Mirror(reflecting: asr).descendant("whisperProvider") as? WhisperProvider
        XCTAssertNotNil(provider)

        let quit = Quit(services)
        let isStuck = await self.waitUntil(5) { transport.isStuck }
        XCTAssertTrue(isStuck, "The account step never returns")
        let isReleased = await self.waitUntil(1) { provider == nil }
        XCTAssertTrue(isReleased, "The model must not wait for the account")
        let didEnd = await self.waitUntil(5) { quit.result != nil }
        XCTAssertTrue(didEnd, "The quit must not wait for the account")
        XCTAssertEqual(quit.result, false, "The app must learn that a step is still running")

        transport.release()
    }

    func testAnOrdinaryQuitTakesLessThanASecond() async throws {
        let library = try self.library()
        let services = try AppServices.forQuitTests(asr: self.speechService(), meetings: library.coordinator,
                                                    account: self.account(StuckTransport(isOpen: true)))
        let started = ContinuousClock.now
        let quit = Quit(services)
        let didEnd = await self.waitUntil(5) { quit.result != nil }

        XCTAssertTrue(didEnd)
        XCTAssertEqual(quit.result, true)
        XCTAssertLessThan(started.duration(to: .now), .seconds(1))
    }

    func testARecordingIsSavedWhileAnotherStepIsStuck() async throws {
        let library = try self.library()
        let transport = StuckTransport()
        let services = try AppServices.forQuitTests(asr: self.speechService(), meetings: library.coordinator,
                                                    account: self.account(transport))
        // Longer than the limit of every other step: a recording has none.
        library.capture.stopDelay = .seconds(4)
        var configuration = MeetingCaptureConfiguration(
            mode: .inRoom, title: "Synthetic meeting", microphone: .init(captureDeviceID: "mic-1", displayName: "Mic")
        )
        configuration.audioStorageMode = .retainedFiles
        configuration.languageCode = "en"
        let session = try await library.coordinator.startRecording(configuration: configuration)

        let quit = Quit(services)
        let didEnd = await self.waitUntil(12) { quit.result != nil }

        XCTAssertTrue(didEnd)
        XCTAssertEqual(library.capture.stopCount, 1, "The recording is stopped in the ordinary way")
        let stored = try await library.store.load(id: session.id)
        let saved = try XCTUnwrap(stored)
        XCTAssertEqual(saved.state, .interrupted)
        XCTAssertNotNil(saved.endedAt)
        XCTAssertEqual(saved.audioTracks.map(\.id), [library.capture.track.id])
        XCTAssertTrue(saved.events.contains { $0.kind == .appTermination })
        transport.release()
    }

    func testEveryStepLeavesItsDurationInTheLogFile() async throws {
        let library = try self.library()
        let transport = StuckTransport()
        let services = try AppServices.forQuitTests(asr: self.speechService(), meetings: library.coordinator,
                                                    account: self.account(transport))
        let before = try self.log().count
        let quit = Quit(services)
        let didEnd = await self.waitUntil(8) { quit.result != nil }
        XCTAssertTrue(didEnd)
        DebugLogger.shared.finishWriting()

        let lines = try self.log().dropFirst(before).split(separator: "\n").filter { $0.contains("Quit step") }
        for name in ["speech model", "meetings", "cloud queue", "clipboard", "saves", "local AI"] {
            XCTAssertEqual(lines.filter { $0.wholeMatch(of: self.line(name, "took")) != nil }.count, 1, name)
        }
        XCTAssertEqual(lines.filter { $0.wholeMatch(of: self.line("account", "is still running after")) != nil }.count, 1)
        transport.release()
    }

    /// The app calls the model for a file directly, so only stopping the file ends the native call before `exit`.
    func testAFileBeingTranscribedIsStoppedBeforeTheQuitEnds() async throws {
        let model = BusyModel(stopsWhenCancelled: true)
        let file = try await self.transcribing(with: model)
        let quit = try self.quit(during: file)
        let didEnd = await self.waitUntil(5) { quit.result != nil }

        XCTAssertTrue(didEnd)
        XCTAssertEqual(quit.result, true)
        XCTAssertFalse(model.isBusy, "`exit` must not meet a model in use")
        model.release()
        _ = await file.work.result
    }

    func testAModelThatStaysInUseIsAnUnfinishedStep() async throws {
        let model = BusyModel(stopsWhenCancelled: false)
        let file = try await self.transcribing(with: model)
        let quit = try self.quit(during: file)
        let didEnd = await self.waitUntil(6) { quit.result != nil }

        XCTAssertTrue(didEnd, "The quit must not wait for the file")
        XCTAssertTrue(model.isBusy)
        XCTAssertEqual(quit.result, false, "The process must end without the destructors of ggml")
        model.release()
        _ = await file.work.result
    }

    func testTextOfAFileThatIsFinishedDuringTheQuitIsSaved() async throws {
        let model = BusyModel(stopsWhenCancelled: false)
        let file = try await self.transcribing(with: model)
        let quit = try self.quit(during: file)
        let isCancelled = await self.waitUntil(2) { model.wasCancelled }
        XCTAssertTrue(isCancelled)
        model.release()
        let didEnd = await self.waitUntil(5) { quit.result != nil }

        XCTAssertTrue(didEnd)
        XCTAssertEqual(quit.result, true)
        XCTAssertEqual(FileTranscriptionHistoryStore(defaults: file.defaults).entries.map(\.text), ["Synthetic text"])
        _ = await file.work.result
    }

    /// Dictated text that no app has read stays on the clipboard for a late paste. A quit is the last chance to undo that.
    func testTheClipboardOfThePersonComesBack() async throws {
        let pasteboard = NSPasteboard(name: .init("QuitWithoutWaitingTests.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("Copied before", forType: .string)
        let delivery = PasteDeliveryCoordinator(pasteboard: SystemPasteboardManager(pasteboard: pasteboard), commandPoster: NoPaste(),
                                                readTimeoutNanoseconds: .max)
        let delivered = await delivery.deliver("Dictated", preserveTranscriptOnClipboard: false)
        XCTAssertEqual(delivered, .commandPosted)
        delivery.runPendingSettlementForTesting(readTimedOut: true)
        XCTAssertEqual(pasteboard.pasteboardItems?.first?.types.contains(.init("org.nspasteboard.TransientType")), true)

        let quit = try Quit(AppServices.forQuitTests(asr: self.speechService(), meetings: nil,
                                                     account: self.account(StuckTransport(isOpen: true)), pasteDelivery: delivery))
        let didEnd = await self.waitUntil(5) { quit.result != nil }

        XCTAssertTrue(didEnd)
        XCTAssertEqual(pasteboard.string(forType: .string), "Copied before")
    }

    /// The server has taken the old refresh token by then. Ending before the new one is stored means a new sign-in.
    func testAQuitWaitsForTheNewRefreshTokenToBeStored() async throws {
        // Longer than the limit of a step.
        let transport = SlowRefresh(answersAfter: .seconds(4)), credentials = StoredGrant()
        let lifecycle = OpenLifecycle()
        let account = AccountSessionService(
            configuration: AccountConfiguration(
                issuer: SlowRefresh.issuer, apiBaseURL: URL(string: "https://api.example")!, clientID: "synthetic-native",
                apiAudience: "synthetic-api", bundleIdentifier: "ai.synthetic.voice"
            ),
            browser: NoBrowser(), transport: transport, credentials: credentials, lifecycle: lifecycle
        )
        let restoration = Task { await account.restore() }
        let isAsking = await self.waitUntil(2) { transport.isAsking }
        XCTAssertTrue(isAsking)

        let quit = Quit(AppServices.forQuitTests(asr: self.speechService(), meetings: nil, account: account))
        let didEnd = await self.waitUntil(10) { quit.result != nil }

        XCTAssertTrue(didEnd)
        XCTAssertEqual(credentials.refreshToken, "new", "The next launch must find the token that still works")
        XCTAssertEqual(quit.result, true)
        await restoration.value
    }

    func testTheBlockingStepReturnsAtItsLimit() {
        let started = ContinuousClock.now
        XCTAssertTrue(QuitStep.runBlocking("quick", limit: .seconds(5)) { await Task.yield() })
        var release: CheckedContinuation<Void, Never>?
        XCTAssertFalse(QuitStep.runBlocking("stuck", limit: .milliseconds(200)) {
            await withCheckedContinuation { release = $0 }
        })
        XCTAssertLessThan(started.duration(to: .now), .seconds(3))
        release?.resume()
    }

    /// The abort came from `exit`. With a model still in use the process ends without it, after the log is written.
    func testTheProcessSkipsTheDestructorsOnlyWhenAStepIsStillRunning() throws {
        var codes: [Int32] = []
        QuitStep.endProcess(everyStepFinished: true) { codes.append($0) }
        XCTAssertEqual(codes, [])

        let marker = "Synthetic line \(UUID().uuidString)"
        DebugLogger.shared.info(marker, source: "Quit")
        var wasLogged = false
        QuitStep.endProcess(everyStepFinished: false) {
            codes.append($0)
            wasLogged = (try? self.log().contains(marker)) == true
        }
        XCTAssertEqual(codes, [0])
        XCTAssertTrue(wasLogged, "The last lines are in the file before the process ends")
    }

    /// Runs the quit of the app's own services without waiting for it.
    @MainActor
    private final class Quit {
        private(set) var result: Bool?

        init(_ services: AppServices) {
            Task { @MainActor in self.result = await services.shutdownForTermination() }
        }
    }

    private struct Library {
        let store: MeetingSessionStore
        let capture: SlowCapture
        let coordinator: MeetingSessionCoordinator
    }

    private func library() throws -> Library {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuitWithoutWaitingTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "QuitWithoutWaiting.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        self.addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let settings = SettingsStore(defaults: defaults)
        settings.selectedSpeechModel = .whisperTiny
        let store = MeetingSessionStore(rootDirectory: directory), capture = SlowCapture()
        // A missing recognizer defers the text; the recording itself goes on.
        let coordinator = MeetingSessionCoordinator(
            store: store, capture: capture, processing: NoProcessing(), audioArbiter: OpenArbiter(), settings: settings,
            validateRecordingModels: { throw MeetingModelInstaller.InstallError.wrongPackage },
            registeredModelsExistOnDisk: { _ in false }
        )
        return Library(store: store, capture: capture, coordinator: coordinator)
    }

    private struct FileWork {
        let asr: ASRService
        let service: FileTranscriptionService
        let defaults: PrivateProfileDefaults
        let work: Task<TranscriptionResult, any Error>
    }

    /// The app's own file transcription, already inside the call to the model.
    private func transcribing(with model: BusyModel) async throws -> FileWork {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuitWithoutWaitingTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "QuitWithoutWaiting.\(UUID().uuidString)"
        let backing = try XCTUnwrap(UserDefaults(suiteName: suite))
        let speakerLabels = SettingsStore.shared.fileTranscriptionSpeakerLabelsEnabled
        SettingsStore.shared.fileTranscriptionSpeakerLabelsEnabled = false
        self.addTeardownBlock { @MainActor in
            SettingsStore.shared.fileTranscriptionSpeakerLabelsEnabled = speakerLabels
            backing.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let file = directory.appendingPathComponent("synthetic.wav")
        try Self.writeSecond(to: file)

        let asr = self.speechService()
        asr.modelProvidersForTesting[.whisperTiny] = model
        asr.isAsrReady = true
        let defaults = PrivateProfileDefaults(guestDefaults: backing)
        let service = FileTranscriptionService(asrService: asr, historyStore: FileTranscriptionHistoryStore(defaults: defaults))
        let work = Task { try await service.transcribeFile(file) }
        let isBusy = await self.waitUntil(5) { model.isBusy }
        XCTAssertTrue(isBusy, "The file must have reached the model")
        return FileWork(asr: asr, service: service, defaults: defaults, work: work)
    }

    private func quit(during file: FileWork) throws -> Quit {
        let account = try self.account(StuckTransport(isOpen: true))
        return Quit(AppServices.forQuitTests(asr: file.asr, meetings: nil, account: account, files: file.service))
    }

    private static func writeSecond(to url: URL) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
        buffer.frameLength = 16_000
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        samples.update(repeating: 0.25, count: 16_000)
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
    }

    private func speechService() -> ASRService {
        // Its own residency: ending the shared one would refuse every later model load of the test host.
        ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
    }

    private func account(_ transport: StuckTransport) throws -> AccountSessionService {
        AccountSessionService(configuration: nil, browser: NoBrowser(), transport: transport, credentials: NoCredentials())
    }

    private func log() throws -> String {
        try String(contentsOf: FileLogger.shared.currentLogFileURL(), encoding: .utf8)
    }

    /// A step line has the step and its time, and nothing about the person.
    private func line(_ step: String, _ outcome: String) -> Regex<AnyRegexOutput> {
        // The pattern is fixed text of this file.
        // swiftlint:disable:next force_try
        try! Regex(#"\[[0-9:.]+\] \[(INFO|WARN)\] \[Quit\] Quit step \#(step) \#(outcome) [0-9]+ ms"#)
    }

    private func waitUntil(_ seconds: TimeInterval, _ predicate: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !predicate(), Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        return predicate()
    }
}

/// The last thing an account does at quit is closing its connection. This one never does.
private final nonisolated class StuckTransport: AccountTransporting, @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen: Bool
    private var waiting: CheckedContinuation<Void, Never>?
    var isStuck: Bool { self.lock.withLock { self.waiting != nil } }

    init(isOpen: Bool = false) { self.isOpen = isOpen }

    func shutdown() async {
        await withCheckedContinuation { continuation in
            let isOpen = self.lock.withLock {
                if !self.isOpen { self.waiting = continuation }
                return self.isOpen
            }
            if isOpen { continuation.resume() }
        }
    }

    func release() {
        let waiting = self.lock.withLock {
            self.isOpen = true
            defer { self.waiting = nil }
            return self.waiting
        }
        waiting?.resume()
    }

    func authorizationURL(state: String, nonce: String, challenge: String) async throws -> URL { throw AccountError.unconfigured }
    func exchange(code: String, verifier: String, nonce: String) async throws -> AccountTokenResponse { throw AccountError.unconfigured }
    func refresh(_ grant: AccountGrant) async throws -> AccountTokenResponse { throw AccountError.unconfigured }
    func account(accessToken: String) async throws -> AccountSnapshot { throw AccountError.unconfigured }
    func revoke(refreshToken: String) async throws {}
}

/// A model in the middle of a native call. Whisper ends such a call when it is cancelled, other models may not.
@MainActor
private final class BusyModel: TranscriptionProvider {
    let name = "Busy synthetic model"
    let isAvailable = true
    let isReady = true
    private let stopsWhenCancelled: Bool
    private var isReleased = false
    private(set) var isBusy = false
    private(set) var wasCancelled = false

    init(stopsWhenCancelled: Bool) { self.stopsWhenCancelled = stopsWhenCancelled }

    func prepare(progressHandler: ((ModelPreparationProgress) -> Void)?) async throws {}

    func transcribe(_ samples: [Float]) async throws -> ASRTranscriptionResult {
        self.isBusy = true
        defer { self.isBusy = false }
        while !self.isReleased {
            if Task.isCancelled {
                self.wasCancelled = true
                if self.stopsWhenCancelled { throw CancellationError() }
            }
            // Not `Task.sleep`, which returns at once in a cancelled task.
            await withCheckedContinuation { next in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { next.resume() }
            }
        }
        return ASRTranscriptionResult(text: "Synthetic text", confidence: 1)
    }

    func release() { self.isReleased = true }
}

@MainActor private final class NoPaste: PasteCommandPosting {
    func postGlobalPasteCommand() async -> Bool { true }
}

/// A server that takes the old token at once and answers late.
private final nonisolated class SlowRefresh: AccountTransporting, @unchecked Sendable {
    static let issuer = URL(string: "https://identity.example/realms/pichi")!
    private let lock = NSLock()
    private let delay: Duration
    private var asked = false
    var isAsking: Bool { self.lock.withLock { self.asked } }

    init(answersAfter delay: Duration) { self.delay = delay }

    func refresh(_ grant: AccountGrant) async throws -> AccountTokenResponse {
        self.lock.withLock { self.asked = true }
        try await Task.sleep(for: self.delay)
        return AccountTokenResponse(accessToken: "new", refreshToken: "new", expiresAt: Date().addingTimeInterval(3600),
                                    subject: grant.identity.subject)
    }

    func account(accessToken: String) async throws -> AccountSnapshot { throw AccountError.networkUnavailable }
    func authorizationURL(state: String, nonce: String, challenge: String) async throws -> URL { throw AccountError.unconfigured }
    func exchange(code: String, verifier: String, nonce: String) async throws -> AccountTokenResponse { throw AccountError.unconfigured }
    func revoke(refreshToken: String) async throws {}
}

private final nonisolated class StoredGrant: AccountCredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var grant = AccountGrant(
        identity: AccountIdentity(issuer: SlowRefresh.issuer.absoluteString, subject: "synthetic", internalUserID: "synthetic"),
        accessToken: "old", refreshToken: "old", expiresAt: Date(timeIntervalSince1970: 0), nonce: "synthetic"
    )
    var refreshToken: String { self.lock.withLock { self.grant.refreshToken } }
    func load() async throws -> AccountGrant? { self.lock.withLock { self.grant } }
    func save(_ grant: AccountGrant) async throws { self.lock.withLock { self.grant = grant } }
    func clear() async throws {}
}

@MainActor private final class OpenLifecycle: AccountSessionLifecycle {
    let isAccountIsolationReady = true
    func transition(from: AccountContext?, to: AccountContext?, generation: UUID) async throws {}
}

@MainActor private final class NoBrowser: AccountBrowserAuthenticating {
    func authenticate(url: URL, callbackScheme: String) async throws -> URL { throw AccountError.unconfigured }
    func authenticate(url: URL, callbackScheme: String, requiresExplicitIdentity: Bool) async throws -> URL {
        throw AccountError.unconfigured
    }

    func cancel() {}
}

private nonisolated struct NoCredentials: AccountCredentialStoring {
    func load() async throws -> AccountGrant? { nil }
    func save(_ grant: AccountGrant) async throws {}
    func clear() async throws {}
}

/// A microphone that takes its time to close its file.
private final class SlowCapture: MeetingCaptureControlling, @unchecked Sendable {
    let track = MeetingAudioTrack(
        id: UUID(), kind: .microphone, sourceIdentifier: "mic-1", sourceDisplayName: "Mic", format: nil,
        timebase: MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1,
                                          firstPresentationTime: nil),
        health: .waiting, chunks: []
    )
    var stopDelay: Duration = .zero
    private(set) var stopCount = 0

    func preflightPermissions() async throws {}

    func start(
        session: MeetingSession,
        configuration: MeetingCaptureConfiguration,
        sessionDirectory: URL,
        eventHandler: @escaping @Sendable (MeetingCaptureEvent) -> Void,
        liveAudioHandler: (@Sendable (MeetingAudioTrackKind, CMSampleBuffer) -> Void)?
    ) async throws -> MeetingCaptureStartResult {
        MeetingCaptureStartResult(tracks: [self.track], firstPresentationTime: nil)
    }

    func stop(sessionID: MeetingSessionID) async throws -> MeetingCaptureStopResult {
        self.stopCount += 1
        try? await Task.sleep(for: self.stopDelay)
        return MeetingCaptureStopResult(tracks: [self.track], stoppedAt: Date())
    }

    func shutdownForTermination() async {}
}

private final class NoProcessing: MeetingProcessingControlling {
    func process(
        session: MeetingSession,
        sessionDirectory: URL,
        progress: @escaping @MainActor (MeetingProcessingStage) -> Void
    ) async throws -> MeetingProcessingResult {
        throw CancellationError()
    }
}

@MainActor
private final class OpenArbiter: MeetingAudioActivityArbitrating {
    func acquireMeetingCapture() async throws -> MeetingAudioActivityLease { MeetingAudioActivityLease(id: UUID()) }
    func release(_ lease: MeetingAudioActivityLease) async {}
}
#endif
