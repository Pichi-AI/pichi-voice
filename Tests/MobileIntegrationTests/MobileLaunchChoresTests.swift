import Combine
import XCTest
@testable import PichiVoiceMobile

/// A launch also reads the history and checks model files. A recording asked for by another app
/// takes the models right after its link is answered, so those chores wait while it runs.
@MainActor
final class MobileLaunchChoresTests: XCTestCase {
    func testLaunchPreparationWaitsWhileARecordingIsUnderWay() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Synthetic launch regression requires an owned simulator")
        #else
        let name = "LaunchChores.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let previousProfile = PrivateProfileStorage.current
        PrivateProfileStorage.select(try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: root))
        let store = HeldStartStore(inner: MeetingSessionStore(rootDirectory: root.appendingPathComponent("Meetings")))
        var preparations = 0
        let required = MobileRequiredResources(prepareSpeech: { preparations += 1 }, speakerStore: { _ in nil })
        let account = AccountSessionService(configuration: nil, browser: ColdHistoryBrowser(),
            transport: ColdHistoryTransport(), credentials: SavedAccountUnusedCredentials())
        let settings = SettingsStore(defaults: defaults)
        let dictionary = MobileWordDictionary(folder: root.appendingPathComponent("Dictionaries"), settings: settings)
        var dictionaryReads = 0
        let services = AppServices(store: store, settings: settings,
            meetingModelResidency: MeetingModelResidencyCoordinator(), accountSession: account,
            requiredResources: required, wordDictionary: {
                dictionaryReads += 1
                return dictionary
            })
        addTeardownBlock { @MainActor in
            await store.release()
            await services.shutdownForTermination()
            PrivateProfileStorage.select(previousProfile)
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        let coordinator = services.meetingSessionCoordinator
        let configuration = MeetingCaptureConfiguration(mode: .inRoom, title: "Synthetic",
            microphone: .init(captureDeviceID: "synthetic", displayName: "Synthetic microphone"))
        // The start is held where it first asks the store, as a recording that is under way.
        let start = Task { try await coordinator.startRecording(configuration: configuration) }
        try await wait { await store.isHolding }
        XCTAssertTrue(coordinator.hasPendingStart)

        await services.signalUIReady()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(preparations, 0, "Model preparation beside a recording takes the models away from its live text")
        XCTAssertEqual(dictionaryReads, 0, "the recording under way reads its own dictionary")

        await store.release()
        let outcome = await start.result
        XCTAssertThrowsError(try outcome.get())
        try await wait { preparations == 1 }
        XCTAssertEqual(dictionaryReads, 1, "the dictionaries are ready before the first recording asks for them")
        #endif
    }

    func testCommittedProfileCanFinishStartupAfterTheInitialRecoveryWasInterrupted() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Synthetic launch regression requires an owned simulator")
        #else
        let name = "InterruptedLaunch.\(UUID().uuidString)"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let previous = PrivateProfileStorage.current, admitted = PrivateProfileStorage.acceptsNewWork
        let first = try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: root)
        let next = try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: root)
        PrivateProfileStorage.select(first)
        let store = HeldStartStore(inner: MeetingSessionStore(rootDirectory: root.appendingPathComponent("Meetings")), holdRecovery: true)
        let account = AccountSessionService(configuration: nil,
            browser: ColdHistoryBrowser(),
            transport: ColdHistoryTransport(),
            credentials: SavedAccountUnusedCredentials())
        let settings = SettingsStore(defaults: defaults)
        let dictionary = MobileWordDictionary(folder: root.appendingPathComponent("Dictionaries"), settings: settings)
        var checked: [PrivateProfileSnapshot] = [], indexed: [PrivateProfileSnapshot] = []
        let required = MobileRequiredResources(prepareSpeech: {
            checked.append(PrivateProfileStorage.current)
        }, speakerStore: { _ in nil })
        let services = AppServices(
            store: store,
            settings: settings,
            meetingModelResidency: MeetingModelResidencyCoordinator(),
            accountSession: account,
            requiredResources: required,
            wordDictionary: {
                indexed.append(PrivateProfileStorage.current)
                return dictionary
            })
        let startup = Task { await services.signalUIReady() }
        addTeardownBlock { @MainActor in
            await store.release()
            await startup.value
            await services.shutdownForTermination()
            PrivateProfileStorage.select(previous)
            if !admitted { PrivateProfileStorage.closeAdmission() }
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        try await wait { await store.isHolding }
        PrivateProfileStorage.conceal(generation: UUID())
        await store.release()
        await startup.value
        XCTAssertTrue(indexed.isEmpty)
        XCTAssertTrue(checked.isEmpty)
        try await services.meetingSessionCoordinator.prepareForPrivateProfileTransition()
        await services.restorePrivateSourcesAfterCommit()
        XCTAssertTrue(indexed.isEmpty, "Admission is still closed")
        PrivateProfileStorage.select(next)
        await services.restorePrivateSourcesAfterCommit()
        try await wait { !checked.isEmpty }
        await services.restorePrivateSourcesAfterCommit()
        XCTAssertEqual(indexed, [next])
        XCTAssertEqual(checked, [next])
        #endif
    }

    private func makeIdleFixture(
        configure: (SettingsStore) -> Void = { _ in }
    ) throws -> (ObservedDefaults, SettingsStore, AppServices) {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Synthetic resource observation requires an owned simulator")
        #else
        let name = "IdlePreparation.\(UUID().uuidString)"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let defaults = try XCTUnwrap(ObservedDefaults(suiteName: name))
        let settings = SettingsStore(defaults: defaults)
        configure(settings)
        let account = AccountSessionService(
            configuration: nil,
            browser: ColdHistoryBrowser(),
            transport: ColdHistoryTransport(),
            credentials: SavedAccountUnusedCredentials())
        let services = AppServices(
            store: MeetingSessionStore(rootDirectory: root),
            capture: MobileKioskRecordingTests.SyntheticCapture(),
            settings: settings,
            meetingModelResidency: MeetingModelResidencyCoordinator(),
            accountSession: account,
            requiredResources: MobileRequiredResources(prepareSpeech: {}, speakerStore: { _ in nil }))
        addTeardownBlock { @MainActor in
            await services.shutdownForTermination()
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        return (defaults, settings, services)
        #endif
    }

    // The observer tasks inherit the batch until the last one exits.
    private func observeIdleUpdates(during send: @MainActor () async throws -> Void) async throws {
        weak var outstanding: ObservedDefaults.Batch?
        try await ObservedDefaults.$batch.withValue(ObservedDefaults.Batch(SettingsStore.Keys.meetingRecordingDefaults)) {
            outstanding = ObservedDefaults.batch
            try await send()
        }
        try await wait { outstanding == nil }
    }

    func testIdlePreparationRefreshesOnceForLanguageOnlyChange() async throws {
        let original = MeetingRecordingDefaults(
            isConfigured: true,
            mode: .inRoom,
            applicationBundleIdentifier: nil,
            microphoneCaptureDeviceID: nil,
            microphoneCoreAudioUID: nil,
            microphoneRole: .shared,
            languageCode: "ru")
        let (defaults, settings, _) = try makeIdleFixture { settings in
            settings.selectedSpeechModel = .whisperTiny
            settings.meetingRecordingDefaults = original
        }
        let languages = try XCTUnwrap(PichiMeetingProviderFactory.registeredLanguageCodes(for: settings.selectedSpeechModel.rawValue))
        XCTAssertTrue(languages.isSuperset(of: ["ru", "en"]))
        XCTAssertEqual(settings.meetingRecordingDefaults, original)
        let backend = settings.meetingTranscriptionBackendID
        var updated = original
        updated.languageCode = "en"
        var changes: [MeetingRecordingDefaults] = []
        let observer = settings.objectWillChange.sink { changes.append(settings.meetingRecordingDefaults) }
        defer { observer.cancel() }

        @MainActor func saveAndCountIdleReads() async throws -> Int {
            var afterWrite = 0
            try await observeIdleUpdates {
                settings.meetingRecordingDefaults = updated
                // Exclude synchronous reads of the previous value by the setter and our observer.
                afterWrite = defaults.readCount
            }
            return defaults.readCount - afterWrite
        }

        let changed = try await saveAndCountIdleReads()
        XCTAssertEqual(changes, [original])
        XCTAssertEqual(changed, 1)
        XCTAssertEqual(settings.meetingRecordingDefaults, updated)
        let repeated = try await saveAndCountIdleReads()
        XCTAssertEqual(changes, [original])
        XCTAssertEqual(repeated, 0)
        XCTAssertEqual(settings.selectedSpeechModel, .whisperTiny)
        XCTAssertEqual(settings.meetingTranscriptionBackendID, backend)
    }

    func testIdlePreparationSkipsOnlyLiveTextNotifications() async throws {
        let (defaults, settings, services) = try makeIdleFixture()
        // Each idle decision reads the recording language once, even when the inactive scene
        // precludes preparation.
        @MainActor func configurationReads(during send: @MainActor () async throws -> Void) async throws -> Int {
            let before = defaults.readCount
            try await observeIdleUpdates(during: send)
            return defaults.readCount - before
        }

        let controls = try await configurationReads {
            settings.meetingSaveAudio = false
            services.asr.objectWillChange.send()
            services.requiredResources.objectWillChange.send()
        }
        XCTAssertEqual(controls, 3, "Settings, ASR and required resources each trigger a decision")

        let coordinator = services.meetingSessionCoordinator
        var all = 0, words = 0, pending = 0
        let observers = [
            coordinator.objectWillChange.sink { all += 1 },
            coordinator.$liveTranscript.dropFirst().sink { _ in words += 1 },
            coordinator.$pendingSpeech.dropFirst().sink { _ in pending += 1 },
        ]
        defer { observers.forEach { $0.cancel() } }
        // Clearing an idle coordinator publishes both live snapshots among ordinary state
        // changes. No account switch, recording or model preparation is needed.
        let repetitions = 8
        let reads = try await configurationReads {
            for _ in 0..<repetitions { try await coordinator.prepareForPrivateProfileTransition() }
        }
        XCTAssertEqual(words, repetitions)
        XCTAssertEqual(pending, repetitions)
        XCTAssertGreaterThan(all, words + pending)
        print("[IDLE_PREPARATION] signals=\(all) liveTranscript=\(words) pendingSpeech=\(pending) configurationReads=\(reads) controlReads=\(controls)")
        XCTAssertEqual(reads, all - words - pending, "Only non-text coordinator notifications should rebuild the idle configuration")
    }

    private nonisolated final class ObservedDefaults: UserDefaults {
        final class Batch: Sendable {
            let key: String
            init(_ key: String) { self.key = key }
        }

        @TaskLocal static var batch: Batch?
        private let lock = NSLock()
        private var reads = 0
        var readCount: Int { lock.withLock { reads } }

        override func data(forKey key: String) -> Data? {
            if key == Self.batch?.key { lock.withLock { reads += 1 } }
            return super.data(forKey: key)
        }
    }

    private func wait(_ condition: () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while await !condition() {
            guard Date() < deadline else { return XCTFail("Timed out") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private actor HeldStartStore: MeetingSessionStoring {
        private struct Released: Error {}
        private let inner: MeetingSessionStore
        private var gate: CheckedContinuation<Void, Never>?
        private var released = false
        var isHolding: Bool { gate != nil }

        private let holdRecovery: Bool

        init(inner: MeetingSessionStore, holdRecovery: Bool = false) {
            self.inner = inner
            self.holdRecovery = holdRecovery
        }

        func prepareAutomaticCapture() async throws -> Bool {
            if !released { await withCheckedContinuation { gate = $0 } }
            throw Released()
        }
        func release() {
            released = true
            gate?.resume()
            gate = nil
        }
        func create(_ session: MeetingSession) async throws { try await inner.create(session) }
        func save(_ session: MeetingSession) async throws { try await inner.save(session) }
        func load(id: MeetingSessionID) async throws -> MeetingSession? { try await inner.load(id: id) }
        func loadExistingSource(id: MeetingSessionID, expectedOwnership: MeetingProfileOwnership) async throws
            -> (session: MeetingSession, directory: URL)? {
            try await inner.loadExistingSource(id: id, expectedOwnership: expectedOwnership)
        }
        func loadTranscript(id: MeetingSessionID) async throws -> MeetingSession? { try await inner.loadTranscript(id: id) }
        func loadAll() async throws -> [MeetingSession] { try await inner.loadAll() }
        func loadRecoverable() async throws -> [MeetingSession] {
            if holdRecovery && !released { await withCheckedContinuation { gate = $0 } }
            return try await inner.loadRecoverable()
        }
        func sessionDirectory(for id: MeetingSessionID) async throws -> URL { try await inner.sessionDirectory(for: id) }
        func existingSessionDirectory(for id: MeetingSessionID) async throws -> URL? {
            try await inner.existingSessionDirectory(for: id)
        }
        func delete(id: MeetingSessionID) async throws { try await inner.delete(id: id) }
        func delete(id: MeetingSessionID, expectedOwnership: MeetingProfileOwnership,
                    validating: @Sendable (MeetingSession) throws -> Void) async throws {
            try await inner.delete(id: id, expectedOwnership: expectedOwnership, validating: validating)
        }
        func deleteAudioFiles(for id: MeetingSessionID) async throws { try await inner.deleteAudioFiles(for: id) }
        func deleteAudioFiles(for id: MeetingSessionID, expectedOwnership: MeetingProfileOwnership) async throws {
            try await inner.deleteAudioFiles(for: id, expectedOwnership: expectedOwnership)
        }
    }
}
