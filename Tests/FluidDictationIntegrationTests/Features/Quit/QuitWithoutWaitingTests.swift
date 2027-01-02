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
        // The first test that logs would otherwise tie the log file to its own profile.
        await FileLogger.shared.activateProfile(PrivateProfileStorage.current)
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
        // Sooner than the limit of the stuck step.
        let isReleased = await self.waitUntil(2.5) { provider == nil }
        XCTAssertTrue(isReleased, "The model must not wait for the account")
        let didEnd = await self.waitUntil(5) { quit.result != nil }
        XCTAssertTrue(didEnd, "The quit must not wait for the account")
        XCTAssertEqual(quit.result, false, "The app must learn that a step is still running")

        transport.release()
    }

    /// The app's own profile change. A complete one asks every window and builds them anew, which also asks macOS for the
    /// calendar permission on the main thread.
    func testAnOrdinaryQuitDoesNotBuildTheWindowsAnew() async throws {
        _ = try self.temporaryProfile()
        let library = try self.library(), window = OpenWindow(), profiles = PrivateProfileService()
        try profiles.configure(isBusy: { false }, prepare: {}, activate: { _ in }, endsWithProcess: true)
        profiles.register(window)
        let account = try self.account(StuckTransport(isOpen: true))
        try account.installLifecycle(profiles)
        let services = AppServices.forQuitTests(asr: self.speechService(), meetings: library.coordinator,
                                                account: account, profiles: profiles)
        let windows = profiles.projectionRevision
        let quit = Quit(services)
        let didEnd = await self.waitUntil(5) { quit.result != nil }

        XCTAssertTrue(didEnd)
        XCTAssertEqual(quit.result, true)
        XCTAssertFalse(window.wasAsked, "A quit asks only those whose work would outlive the app")
        XCTAssertEqual(profiles.projectionRevision, windows, "The windows are not built anew for a quit")
        XCTAssertFalse(PrivateProfileStorage.acceptsNewWork, "The quit went through the profile")
    }

    /// The app ends a command after 30 seconds. Without the app nothing does.
    func testACommandStillRunningIsEnded() async throws {
        let root = try self.temporaryProfile(), profiles = PrivateProfileService()
        let service = CommandModeService()
        service.enableNotchOutput = false
        profiles.register(service)
        let marker = root.appendingPathComponent("process")
        service.pendingCommand = .init(id: "synthetic", command: "echo $$ > '\(marker.path)'; exec sleep 25",
                                       workingDirectory: root.path, purpose: nil)
        let command = Task { await service.confirmAndExecute() }
        var process: pid_t = 0
        let isRunning = await self.waitUntil(10) {
            process = (try? String(contentsOf: marker, encoding: .utf8)).flatMap { pid_t($0.dropLast()) } ?? 0
            return process > 0
        }
        XCTAssertTrue(isRunning)
        guard process > 0 else { return }
        XCTAssertEqual(kill(process, 0), 0)

        let quit = try self.quit(ending: profiles)
        let didEnd = await self.waitUntil(6) { quit.result != nil }

        XCTAssertTrue(didEnd)
        XCTAssertEqual(quit.result, true)
        let isGone = kill(process, 0) != 0
        XCTAssertTrue(isGone, "The command must not go on without the app")
        if !isGone { kill(process, SIGKILL) }
        await command.value
    }

    /// An agent that keeps a copy has no plugin between two commands of an update, and nobody would say so.
    func testAnAgentIsNotLeftWithoutItsPlugin() async throws {
        let fixture = try AgentPluginFixture(self, agents: [.claudeCode])
        let model = try await self.outdatedPlugin(fixture)
        try fixture.write("", to: "home/claude/slow")
        model.connect(.claudeCode)
        let isBetween = await self.waitUntil(20) { fixture.exists("home/claude/removed") }
        XCTAssertTrue(isBetween)
        XCTAssertFalse(fixture.exists("home/claude/plugin"))

        let quit = try self.quit(changing: model)
        let didEnd = await self.waitUntil(6) { quit.result != nil }

        XCTAssertTrue(didEnd)
        XCTAssertTrue(fixture.exists("home/claude/plugin"), "The app ends only after the new copy is there")
        XCTAssertEqual(quit.result, true)
        await model.settle()
    }

    /// Until the old plugin is removed there is nothing to wait for.
    func testAnUpdateThatHasRemovedNothingStops() async throws {
        let fixture = try AgentPluginFixture(self, agents: [.claudeCode])
        let model = try await self.outdatedPlugin(fixture)
        try fixture.hang("claude", "plugin install")
        model.connect(.claudeCode)
        let isWaiting = await self.waitUntil(20) { fixture.exists("home/claude/hanging") }
        XCTAssertTrue(isWaiting)

        let quit = try self.quit(changing: model)
        let didEnd = await self.waitUntil(6) { quit.result != nil }

        XCTAssertTrue(didEnd)
        XCTAssertEqual(quit.result, true, "The step ended before its limit")
        XCTAssertTrue(fixture.exists("home/claude/plugin"), "The old plugin stays")
        model.connect(.claudeCode)
        XCTAssertEqual(model.changes, [:], "Nothing new starts during a quit")
        await model.settle()
    }

    /// Connected to an agent that keeps a copy, and then the app moved.
    private func outdatedPlugin(_ fixture: AgentPluginFixture) async throws -> AgentPluginListModel {
        try fixture.write("", to: "home/claude/copies")
        let model = AgentPluginListModel(installer: { fixture.installer }, probe: { _ in .answers })
        await model.refresh()
        model.connect(.claudeCode)
        await model.settle()
        fixture.environment.helper = fixture.root.appendingPathComponent("moved/pichivoice")
        await model.refresh()
        XCTAssertEqual(model.statuses[.claudeCode], .needsUpdate)
        return model
    }

    private func quit(changing agents: AgentPluginListModel) throws -> Quit {
        try Quit(AppServices.forQuitTests(asr: self.speechService(), meetings: nil,
                                          account: self.account(StuckTransport(isOpen: true)), agentPlugins: agents))
    }

    /// The copies lie in a hidden folder beside the file the person asked for, so nobody would find them.
    func testAnExportLeavesNoCopiesOfPrivateSoundBehind() async throws {
        let root = try self.temporaryProfile(), profiles = PrivateProfileService()
        let recording = root.appendingPathComponent("recording"), chosen = root.appendingPathComponent("chosen")
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        let session = try Self.recordedMeeting(in: recording)
        let page = MeetingViewPrivateProjection()
        profiles.register(page)
        var hasEnded = false
        page.run(isExport: true) { _ in
            _ = try? await MeetingAudioExporter.export(of: session, from: recording, into: chosen, copyItem: { source, copy in
                try FileManager.default.copyItem(at: source, to: copy)
                // The next copy of a long meeting, until somebody ends it.
                let deadline = Date().addingTimeInterval(15)
                while !Task.isCancelled, Date() < deadline { usleep(10_000) }
            })
            hasEnded = true
        }
        let copies = { (try? FileManager.default.subpathsOfDirectory(atPath: chosen.path)) ?? [] }
        let isCopying = await self.waitUntil(10) { copies().contains { $0.hasSuffix(".wav") } }
        XCTAssertTrue(isCopying)

        let quit = try self.quit(ending: profiles)
        let didEnd = await self.waitUntil(6) { quit.result != nil }

        XCTAssertTrue(didEnd)
        XCTAssertEqual(quit.result, true)
        XCTAssertEqual(copies(), [])
        try await page.prepareForPrivateProfileTransition()
        XCTAssertTrue(hasEnded)
    }

    func testAnAcceptedCorrectionIsStoredBeforeTheQuitEnds() async throws {
        let root = try self.temporaryProfile(), profiles = PrivateProfileService()
        SettingsStore.shared.dictionaryCorrectionArchiveEnabled = true
        let saves = DictionaryCorrectionArchiveSaveCoordinator()
        profiles.register(saves)
        let recording = try XCTUnwrap(DictionaryCorrectionRecording(
            model: "synthetic", rawTranscript: "one two", samples: [0, 0.25, -0.5, 0],
            archiveAdmission: .capture(filePersistenceAllowed: true)
        ))
        let example = try XCTUnwrap(DictionaryCorrectionExample.make(
            id: UUID(), recording: recording, before: "one two", after: "one three",
            insertedRange: NSRange(location: 0, length: 7), heardWord: "two", correctedWord: "three"
        ))
        let folder = root.appendingPathComponent("examples"), archive = DictionaryCorrectionArchive(directory: folder)
        let isAccepted = saves.accept(example, archive: { example in
            // A slow disk. Not `Task.sleep`, which returns at once in a cancelled task.
            await withCheckedContinuation { next in
                DispatchQueue.global().asyncAfter(deadline: .now() + 1) { next.resume() }
            }
            try await archive.saveAccepted(example)
        })
        XCTAssertTrue(isAccepted)

        let quit = try self.quit(ending: profiles)
        let didEnd = await self.waitUntil(6) { quit.result != nil }

        XCTAssertTrue(didEnd)
        XCTAssertEqual(quit.result, true)
        let stored = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        XCTAssertEqual(Set(stored), [example.id.uuidString, "README.txt"])
        await saves.retireAndJoin()
    }

    /// A route keeps the sound it was sent in a temporary file and removes it when it ends.
    func testARequestToTheLocalAPIEndsBeforeTheQuit() async throws {
        let port = try LocalAPIRequestLifetimeTests.availableLoopbackPort()
        let server = LocalAPIServer(), profiles = PrivateProfileService()
        profiles.register(server)
        self.addTeardownBlock { @MainActor in await server.stop().value }
        server.start(configuration: .init(enabled: true, port: port))
        try await LocalAPIRequestLifetimeTests.waitUntilAccepting(port: port)
        // The body never comes, so the route is still running at the quit.
        let client = try RawLoopbackConnection(port: port)
        try client.send("POST /v1/postprocess HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n"
            + "Content-Type: application/json\r\nContent-Length: 11\r\n\r\n")
        try await Task.sleep(for: .milliseconds(200))

        let quit = try self.quit(ending: profiles)
        let didEnd = await self.waitUntil(6) { quit.result != nil }

        XCTAssertTrue(didEnd)
        XCTAssertEqual(quit.result, true)
        XCTAssertThrowsError(try RawLoopbackConnection(port: port), "The server must have ended with its routes")
        withExtendedLifetime(client) {}
    }

    /// A save that never returns holds the gate of the meetings. It must not use up the time of the last save behind it.
    func testTheMeetingOnThePageIsSavedAlthoughAnotherSaveIsStuck() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuitWithoutWaitingTests-\(UUID().uuidString)", isDirectory: true)
        self.addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let files = MeetingSessionStore(rootDirectory: directory)
        let sound = directory.appendingPathComponent("sound")
        var finished = try Self.recordedMeeting(in: sound), interrupted = try Self.recordedMeeting(in: sound)
        finished.endedAt = Date()
        try await files.create(finished)
        interrupted.state = .interrupted
        try await files.create(interrupted)
        _ = try await Self.recordedTrack(in: files.sessionDirectory(for: interrupted.id))
        let store = StuckSaveStore(files: files, stuck: finished.id)
        let library = try self.library(store: store)
        await library.coordinator.ensureRestored()
        XCTAssertEqual(library.coordinator.activeSession?.id, interrupted.id)

        let edit = Task { _ = try? await library.coordinator.updateNotes(sessionID: finished.id, to: "Synthetic note") }
        for _ in 0..<200 where await !store.isStuck { try await Task.sleep(for: .milliseconds(10)) }
        let isStuck = await store.isStuck
        XCTAssertTrue(isStuck)
        let quit = try Quit(AppServices.forQuitTests(asr: self.speechService(), meetings: library.coordinator,
                                                     account: self.account(StuckTransport(isOpen: true))))
        let didEnd = await self.waitUntil(6) { quit.result != nil }

        XCTAssertTrue(didEnd)
        XCTAssertEqual(quit.result, true, "The meetings must finish within the limit of their step")
        let saved = try await files.load(id: interrupted.id)
        XCTAssertEqual(saved?.events.map(\.kind), [.appTermination])
        await store.release()
        await edit.value
    }

    func testARecordingIsSavedWhileAnotherStepIsStuck() async throws {
        let library = try self.library()
        let transport = StuckTransport()
        // Longer than the limit of every other step: a recording has none.
        library.capture.stopDelay = .seconds(4)
        var configuration = MeetingCaptureConfiguration(
            mode: .inRoom, title: "Synthetic meeting", microphone: .init(captureDeviceID: "mic-1", displayName: "Mic")
        )
        configuration.audioStorageMode = .retainedFiles
        configuration.languageCode = "en"
        let session = try await library.coordinator.startRecording(configuration: configuration)

        var storedBeforeExport = false
        let services = try AppServices.forQuitTests(asr: self.speechService(), meetings: library.coordinator,
            account: self.account(transport), finishExports: {
                let saved = try? await library.store.loadTranscript(id: session.id)
                storedBeforeExport = library.capture.stopCount == 1 && saved?.state == .interrupted && saved?.endedAt != nil
                return true
            })
        let quit = Quit(services)
        let didEnd = await self.waitUntil(12) { quit.result != nil }

        XCTAssertTrue(didEnd)
        XCTAssertTrue(storedBeforeExport)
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
        for name in ["speech model", "meetings", "cloud queue", "clipboard", "saves", "outside work", "local AI"] {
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

    /// "Restart now" ends in a task, and a task occupies the main queue. No other task starts there, not even the limit of
    /// a step. So the restart asks for its quit the way an update does, through the run loop. Both ask macOS for real.
    func testAQuitAskedForThroughTheRunLoopCanRunItsSteps() async throws {
        let app = NSApplication.shared, delegate = app.delegate, stand = RefusingDelegate()
        app.delegate = stand
        defer { app.delegate = delegate }

        await Task { @MainActor in app.terminate(nil) }.value
        XCTAssertEqual(stand.stepsFinished, [false], "Otherwise this is not the situation of the restart")

        UpdateTerminationScheduler.requestTermination()
        let wasAsked = await self.waitUntil(10) { stand.stepsFinished.count == 2 }
        XCTAssertTrue(wasAsked)
        XCTAssertEqual(stand.stepsFinished.last, true)
    }

    /// The words are recognized, the AI that cleans them up has the text and stays silent, and the person quits.
    func testADictationWaitingForTheAIIsSavedAsRecognized() async throws {
        _ = try self.temporaryProfile()
        let server = try SilentServer()
        defer { server.close() }
        let settings = SettingsStore.shared
        let providerID = "quit-\(UUID().uuidString)", baseURL = "http://127.0.0.1:\(server.port)/v1"
        settings.savedProviders = [.init(id: providerID, name: "Silent", baseURL: baseURL, models: ["synthetic-model"])]
        settings.verifiedProviderFingerprints = [
            ModelRepository.shared.providerKey(for: providerID):
                try XCTUnwrap(CloudTextProvider.connectionFingerprint(baseURL: baseURL, apiKey: "")),
        ]
        settings.selectedProviderID = providerID
        settings.saveTranscriptionHistory = true
        settings.saveAudioWithTranscriptionHistory = true
        settings.returnDictationToStartingField = true
        settings.enableTranscriptionSounds = false

        let asr = try self.recordedDictation()
        // This process itself, so that nothing is ever typed into another app.
        let target = TypingService.RecordingTargetContext(id: UUID(), pid: ProcessInfo.processInfo.processIdentifier,
                                                          bundleIdentifier: Bundle.main.bundleIdentifier, window: nil, element: nil)
        let previousTarget = NotchContentState.shared.recordingTargetContext
        defer { NotchContentState.shared.recordingTargetContext = previousTarget }
        let services = try AppServices.forQuitTests(asr: asr, meetings: nil, account: self.account(StuckTransport(isOpen: true)))
        try await self.withDictationContentView(asr: asr) { view in
            let stopping = Task { await view.stopDictationForTesting(target: target) }
            let isAsked = await self.waitUntil(10) { server.wasAsked }
            XCTAssertTrue(isAsked, "The text must have reached the AI")
            XCTAssertEqual(TranscriptionHistoryStore.shared.entries.count, 0)

            let quit = Quit(services)
            let didEnd = await self.waitUntil(10) { quit.result != nil }

            XCTAssertTrue(didEnd)
            XCTAssertEqual(quit.result, true, "The quit must not wait for the AI")
            let entry = TranscriptionHistoryStore.shared.entries.first
            XCTAssertEqual(entry?.rawText, "Synthetic text")
            XCTAssertEqual(entry?.wasAIProcessed, false)
            XCTAssertNotNil(entry?.audio, "The sound is saved with the text")
            server.close()
            let wasAdmitted = await stopping.value
            XCTAssertTrue(wasAdmitted)
        }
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
        let store: any MeetingSessionStoring
        let capture: SlowCapture
        let coordinator: MeetingSessionCoordinator
    }

    private func library(store given: (any MeetingSessionStoring)? = nil) throws -> Library {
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
        let store = given ?? MeetingSessionStore(rootDirectory: directory), capture = SlowCapture()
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

    /// A second of recorded sound that waits for its stop, without a microphone.
    private func recordedDictation() throws -> ASRService {
        let asr = self.speechService(), model = BusyModel(stopsWhenCancelled: false)
        model.release()
        asr.modelProvidersForTesting[.whisperTiny] = model
        asr.isAsrReady = true
        let lease = try asr.acquireExclusiveActivity(.dictation)
        asr.configureDictationModeSwitchForTesting(ownedLease: lease)
        _ = try asr.beginAdmittedTranscription(lease: lease)
        let capture = DirectCoreAudioLifecycleController(
            packetHandler: asr.recoveryPacketHandlerForTesting,
            inputFactory: { _, _ in throw CocoaError(.fileReadUnknown) },
            fingerprintReader: { _ in throw CocoaError(.fileReadUnknown) },
            installsHardwareListeners: false,
            deviceSnapshotReader: { _ in throw CocoaError(.fileReadUnknown) },
            deviceLivenessReader: { _ in nil },
            deviceResolver: { _ in throw CocoaError(.fileReadUnknown) },
            onFormatInvalidated: { _ in }
        )
        asr.configureAudioRouteRecoveryForTesting(controller: capture, devices: [],
                                                  initialSamples: [Float](repeating: 0.1, count: 16_000))
        return asr
    }

    private func quit(during file: FileWork) throws -> Quit {
        let account = try self.account(StuckTransport(isOpen: true))
        return Quit(AppServices.forQuitTests(asr: file.asr, meetings: nil, account: account, files: file.service))
    }

    /// The quit of an app where only the participants of this profile service have something to end.
    private func quit(ending profiles: PrivateProfileService) throws -> Quit {
        try Quit(AppServices.forQuitTests(asr: self.speechService(), meetings: nil,
                                          account: self.account(StuckTransport(isOpen: true)), profiles: profiles))
    }

    /// A profile of its own, so that no chat, setting or marker reaches the profile of the test host.
    private func temporaryProfile() throws -> URL {
        let original = PrivateProfileStorage.current
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("QuitWithoutWaitingTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let profile = PrivateProfileSnapshot(id: "quit-test-\(UUID().uuidString)", context: nil, generation: UUID(),
                                             rootDirectory: root, legacyRootDirectory: root, isReadable: true)
        PrivateProfileStorage.select(profile)
        SettingsStore.shared.selectedSpeechModel = .whisperTiny
        self.addTeardownBlock { @MainActor in
            PrivateProfileStorage.select(original)
            UserDefaults().removePersistentDomain(forName: AppBrand.storageNamespace + ".private-profile." + profile.id)
            try? FileManager.default.removeItem(at: root)
        }
        return root
    }

    private static func meeting() -> MeetingSession {
        MeetingSession(
            configuration: MeetingCaptureConfiguration(
                mode: .inRoom, title: "Synthetic meeting", microphone: .init(captureDeviceID: "mic-1", displayName: "Mic")
            ),
            startedAt: Date(timeIntervalSinceNow: -60),
            timebase: MeetingTimebaseMetadata(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1,
                                              firstPresentationTime: nil)
        )
    }

    private static func recordedMeeting(in directory: URL) throws -> MeetingSession {
        var session = self.meeting()
        session.state = .completed
        session.audioTracks = [try self.recordedTrack(in: directory)]
        return session
    }

    /// One second of sound, saved the way a recording saves it.
    private static func recordedTrack(in directory: URL) throws -> MeetingAudioTrack {
        let chunk = MeetingAudioChunk(
            id: UUID(), sequence: 0, relativeFilePath: "tracks/microphone/chunk_0.wav",
            presentationStart: MeetingMediaTime(value: 0, timescale: 1000),
            presentationEnd: MeetingMediaTime(value: 1000, timescale: 1000),
            discontinuities: [], sha256: "synthetic", byteCount: 128, finalizationState: .finalized
        )
        let file = chunk.fileURL(relativeTo: directory)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try self.writeSecond(to: file)
        var track = SlowCapture().track
        track.chunks = [chunk]
        return track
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

/// An AI on this Mac that takes a request and never answers it.
@MainActor private final class SilentServer {
    let port: UInt16
    private var descriptor: Int32
    var wasAsked: Bool {
        var state = pollfd(fd: self.descriptor, events: Int16(POLLIN), revents: 0)
        return self.descriptor >= 0 && poll(&state, 1, 0) == 1
    }

    init() throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_len = UInt8(length)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let isListening = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && listen(descriptor, 4) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard isListening else {
            Darwin.close(descriptor)
            throw POSIXError(.EADDRNOTAVAIL)
        }
        self.descriptor = descriptor
        self.port = UInt16(bigEndian: address.sin_port)
    }

    /// Whoever still waits gets an error.
    func close() {
        guard self.descriptor >= 0 else { return }
        Darwin.close(self.descriptor)
        self.descriptor = -1
    }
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

@MainActor private final class OpenWindow: PrivateProfileTransitionParticipant {
    private(set) var wasAsked = false

    func prepareForPrivateProfileTransition() async throws { self.wasAsked = true }
}

/// Stands in for the app's delegate: it runs one step of a quit and then keeps the app open.
@MainActor private final class RefusingDelegate: NSObject, NSApplicationDelegate {
    private(set) var stepsFinished: [Bool] = []

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        self.stepsFinished.append(QuitStep.runBlocking("restart", limit: .seconds(1)) { await Task.yield() })
        return .terminateCancel
    }
}

/// A disk that takes a moment for each meeting and never answers for one of them.
private actor StuckSaveStore: MeetingSessionStoring {
    private let files: MeetingSessionStore
    private let stuck: MeetingSessionID
    private var waiting: CheckedContinuation<Void, Never>?
    var isStuck: Bool { self.waiting != nil }

    init(files: MeetingSessionStore, stuck: MeetingSessionID) {
        self.files = files
        self.stuck = stuck
    }

    func save(_ session: MeetingSession) async throws {
        if session.id == self.stuck {
            await withCheckedContinuation { self.waiting = $0 }
        }
        try await self.files.save(session)
    }

    func release() {
        self.waiting?.resume()
        self.waiting = nil
    }

    func create(_ session: MeetingSession) async throws { try await self.files.create(session) }
    func load(id: MeetingSessionID) async throws -> MeetingSession? { try await self.files.load(id: id) }
    func loadAll() async throws -> [MeetingSession] { try await self.files.loadAll() }
    func loadRecoverable() async throws -> [MeetingSession] { try await self.files.loadRecoverable() }
    func sessionDirectory(for id: MeetingSessionID) async throws -> URL { try await self.files.sessionDirectory(for: id) }
    func existingSessionDirectory(for id: MeetingSessionID) async throws -> URL? {
        try await self.files.existingSessionDirectory(for: id)
    }

    func delete(id: MeetingSessionID) async throws { try await self.files.delete(id: id) }
    func deleteAudioFiles(for id: MeetingSessionID) async throws { try await self.files.deleteAudioFiles(for: id) }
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
