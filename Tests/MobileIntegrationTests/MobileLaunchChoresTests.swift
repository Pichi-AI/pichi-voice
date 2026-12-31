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

    func testAccountAdmissionStartsOneRecoveryWithoutHoldingTheFirstScreen() async throws {
        let (services, store, work) = try makeRecoveryFixture(holdRecovery: true)
        let profile = PrivateProfileStorage.current
        PrivateProfileStorage.closeAdmission()
        let returned = expectation(description: "The account opens while the disk reader is held")
        let opening = Task {
            await services.restoreAccountBeforePrivateUI()
            returned.fulfill()
        }
        addTeardownBlock { @MainActor in
            await store.release()
            await opening.value
        }
        await fulfillment(of: [returned], timeout: 5)
        try await wait { await store.isHolding }
        XCTAssertTrue(services.hasRestoredAccount)
        XCTAssertTrue(PrivateProfileStorage.acceptsNewWork)
        XCTAssertFalse(services.isUIReady)
        XCTAssertTrue(work.indexed.isEmpty)
        XCTAssertTrue(work.checked.isEmpty)

        // The root can disappear during recovery. Its replacement and a second window
        // join the same scan, and only UI readiness admits the rest of startup.
        let joining = expectation(description: "The root joins the held recovery")
        let root = Task {
            joining.fulfill()
            await services.restorePrivateSourcesAfterCommit()
        }
        await fulfillment(of: [joining], timeout: 5)
        root.cancel()
        await store.release()
        await root.value
        await services.restoreAccountBeforePrivateUI()
        await services.restorePrivateSourcesAfterCommit()
        XCTAssertTrue(work.indexed.isEmpty)
        XCTAssertTrue(work.checked.isEmpty)
        await services.signalUIReady()
        try await wait { !work.checked.isEmpty }
        let recoveries = await store.recoveries
        XCTAssertEqual(recoveries, [profile])
        XCTAssertEqual(work.indexed, [profile])
        XCTAssertEqual(work.checked, [profile])
    }

    func testUnlockBeforeUIReadinessRunsOnlyRecovery() async throws {
        let (services, store, work) = try makeRecoveryFixture(holdRecovery: false)
        let profile = PrivateProfileStorage.current
        try await observeIdleUpdates { await services.protectedDataDidBecomeAvailable() }
        let early = await store.recoveries
        XCTAssertEqual(early, [profile])
        XCTAssertFalse(services.isUIReady)
        XCTAssertTrue(work.indexed.isEmpty)
        XCTAssertTrue(work.checked.isEmpty)
        await services.signalUIReady()
        try await wait { !work.checked.isEmpty }
        let all = await store.recoveries
        XCTAssertEqual(all, [profile])
        XCTAssertEqual(work.indexed, [profile])
        XCTAssertEqual(work.checked, [profile])
    }

    func testEarlyRecoveryCannotFollowAReplacementProfileBeforeItsCommit() async throws {
        let (services, store, work) = try makeRecoveryFixture(holdRecovery: false)
        let next = try PrivateProfileStorage.proposed(context: nil, generation: UUID())
        let observer = services.$hasRestoredAccount.filter { $0 }.sink { _ in PrivateProfileStorage.select(next) }
        defer { observer.cancel() }
        try await observeIdleUpdates { await services.restoreAccountBeforePrivateUI() }
        let early = await store.recoveries
        XCTAssertTrue(early.isEmpty)
        XCTAssertTrue(work.indexed.isEmpty)
        XCTAssertTrue(work.checked.isEmpty)
        await services.restorePrivateSourcesAfterCommit()
        let committed = await store.recoveries
        XCTAssertEqual(committed, [next])
    }

    func testClosingAdmissionAsTheAccountOpensPreventsEarlyRecovery() async throws {
        let (services, store, work) = try makeRecoveryFixture(holdRecovery: false)
        let observer = services.$hasRestoredAccount.filter { $0 }.sink { _ in PrivateProfileStorage.closeAdmission() }
        defer { observer.cancel() }
        try await observeIdleUpdates { await services.restoreAccountBeforePrivateUI() }
        XCTAssertFalse(PrivateProfileStorage.acceptsNewWork)
        let early = await store.recoveries
        XCTAssertTrue(early.isEmpty)
        XCTAssertTrue(work.indexed.isEmpty)
        XCTAssertTrue(work.checked.isEmpty)
    }

    func testCommittedProfileCanFinishStartupAfterTheInitialRecoveryWasInterrupted() async throws {
        let (services, store, work) = try makeRecoveryFixture(holdRecovery: true)
        let first = PrivateProfileStorage.current
        let next = try PrivateProfileStorage.proposed(context: nil, generation: UUID())
        let startup = Task { await services.signalUIReady() }
        addTeardownBlock { @MainActor in
            await store.release()
            await startup.value
        }
        try await wait { await store.isHolding }
        PrivateProfileStorage.conceal(generation: UUID())
        await store.release()
        await startup.value
        XCTAssertTrue(work.indexed.isEmpty)
        XCTAssertTrue(work.checked.isEmpty)
        try await services.meetingSessionCoordinator.prepareForPrivateProfileTransition()
        await services.restorePrivateSourcesAfterCommit()
        XCTAssertTrue(work.indexed.isEmpty, "Admission is still closed")
        PrivateProfileStorage.select(next)
        await services.restorePrivateSourcesAfterCommit()
        try await wait { !work.checked.isEmpty }
        await services.restorePrivateSourcesAfterCommit()
        let recoveries = await store.recoveries
        XCTAssertEqual(recoveries, [first, next])
        XCTAssertEqual(work.indexed, [next])
        XCTAssertEqual(work.checked, [next])
    }

    func testSavedProfileRestoresPrivacyAndChecksAccountBeforeUIButPreparesOnlyOnceAfterwards() async throws {
        let (services, settings, probe) = try makePrivacyLaunch(saved: true)
        try await observeIdleUpdates {
            await services.restoreAccountBeforePrivateUI()
            await services.restorePrivateSourcesAfterCommit()
        }
        XCTAssertFalse(services.isUIReady)
        XCTAssertEqual(services.accountSession.context?.workspaceID, "9")
        XCTAssertTrue(services.accountSession.isAwaitingLegacyServerValidation)
        let checks = await probe.validations
        XCTAssertEqual(checks, 1, "Checking the saved account must not wait for the UI")
        XCTAssertTrue(services.privacyActivation.isRequested)
        XCTAssertFalse(settings.meetingPIIRedactionEnabled, "Last run's flag cannot certify readiness")
        XCTAssertEqual(services.privacyActivation.state, .enabling)
        let early = await probe.preparations
        XCTAssertEqual(early, 0)

        // Freeze the real mobile request while preparation is deferred. Without a redactor
        // the final publication gate must reject even a completely recognized synthetic row.
        let configuration = try await services.meetingSessionCoordinator.defaultConfiguration(mode: .inRoom, title: "Synthetic")
        XCTAssertEqual(configuration.piiRedactionEnabled, true)
        let session = MeetingSession(configuration: configuration,
            timebase: .init(startedHostTime: 0, machTimebaseNumerator: 1, machTimebaseDenominator: 1, firstPresentationTime: nil))
        let row = MeetingTranscriptSegment(
            id: UUID(),
            start: .init(value: 0, timescale: 1),
            end: .init(value: 1, timescale: 1),
            sourceTrackID: UUID(),
            speakerID: nil,
            text: "Synthetic private words",
            revision: 1,
            status: .final,
            overlap: .none,
            completeness: .complete)
        do {
            _ = try await MeetingProcessingPipeline.normalizedPublicationSegments(
                [row], speakers: [], session: session, coverageGaps: [], configuration: .init(), redactor: nil, privacyIdentity: nil)
            XCTFail("Unprotected text escaped before privacy was ready")
        } catch MeetingPrivacyPublicationError.redactorUnavailable {}

        try await observeIdleUpdates {
            await services.signalUIReady()
            await services.restorePrivateSourcesAfterCommit()
            await services.signalUIReady()
        }
        let attempts = await probe.preparations
        XCTAssertEqual(attempts, 1, "An early failure followed by automatic retry would load twice")
        guard case .failed = services.privacyActivation.state else { return XCTFail("Missing preparation failure") }
        XCTAssertTrue(settings.meetingPIIRedactionRequested)
        XCTAssertFalse(settings.meetingPIIRedactionEnabled)
    }

    func testFailedEarlyPrivacyRequestNeedsAnExplicitRetry() async throws {
        let (services, settings, probe) = try makePrivacyLaunch(saved: true)
        await services.restoreAccountBeforePrivateUI()
        let activation = services.privacyActivation
        do {
            try await activation.waitUntilReadyIfRequested()
            XCTFail("The early request must fail closed")
        } catch MeetingProcessingError.modelUnavailable {}
        try await observeIdleUpdates { await services.signalUIReady() }
        let attempts = await probe.preparations
        XCTAssertEqual(attempts, 1, "The first screen must not retry a failed foreground request")
        XCTAssertTrue(settings.meetingPIIRedactionRequested)
        XCTAssertFalse(settings.meetingPIIRedactionEnabled)
        do {
            try await activation.waitUntilReadyIfRequested()
            XCTFail("Retry still needs a prepared model")
        } catch MeetingProcessingError.modelUnavailable {}
        let retried = await probe.preparations
        XCTAssertEqual(retried, 2)
    }

    func testLaunchJoinsEarlyGuestStartAndFailsClosedWhenPrivacyIsUnavailable() async throws {
        let (services, settings, probe) = try makePrivacyLaunch(saved: false)
        try await observeIdleUpdates { await services.restoreAccountBeforePrivateUI() }
        XCTAssertTrue(PrivateProfileStorage.current.isGuest)
        XCTAssertFalse(services.isUIReady)
        let early = await probe.preparations
        XCTAssertEqual(early, 0)
        let coordinator = services.meetingSessionCoordinator
        let start = Task {
            try await MobileMeetingRecordingActions.start(
                coordinator: coordinator,
                required: services.requiredResources,
                privacyActivation: services.privacyActivation,
                settings: settings,
                waitsForModels: false)
        }
        addTeardownBlock { @MainActor in
            await probe.release()
            start.cancel()
            _ = await start.result
        }
        try await wait { await probe.preparations == 1 }
        XCTAssertNil(coordinator.activeSession)
        await services.signalUIReady()
        await probe.release()
        do {
            try await start.value
            XCTFail("A recording must not start after privacy preparation failed")
        } catch MeetingProcessingError.modelUnavailable {}
        let attempts = await probe.preparations
        XCTAssertEqual(attempts, 1)
        XCTAssertNil(coordinator.activeSession)
        XCTAssertTrue(settings.meetingPIIRedactionRequested)
        XCTAssertFalse(settings.meetingPIIRedactionEnabled)
    }

    private func makePrivacyLaunch(saved: Bool) throws -> (AppServices, SettingsStore, OfflineLaunch) {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Synthetic launch regression requires an owned simulator")
        #else
        let name = "PrivacyLaunch.\(UUID().uuidString)"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let previous = PrivateProfileStorage.current, admitted = PrivateProfileStorage.acceptsNewWork
        let guest = try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: root)
        let origin = try XCTUnwrap(URL(string: "https://\(UUID().uuidString.lowercased()).example"))
        let configuration = LegacyAccountConfiguration(apiBaseURL: origin, bundleIdentifier: "ai.example.voice")
        let snapshot = AccountSnapshot(
            schemaVersion: 1,
            account: .init(id: "41", displayName: "Synthetic", email: nil),
            identity: .init(issuer: "", subject: "", legacyOrigin: origin.absoluteString),
            organizations: [.init(id: "7", name: "Demo", workspaces: [.init(id: "9", name: "Demo", capabilities: ["recordings:import"])])],
            activeOrganizationID: "7")
        let context = AccountContext(identity: snapshot.stableIdentity, organizationID: "7", workspaceID: "9", generation: UUID())
        let profile = try PrivateProfileStorage.proposed(context: context, generation: context.generation, legacyRootDirectory: root)
        let cookie = LegacyAccountCookie(value: "synthetic", receivedAt: Date(), expiresAt: Date().addingTimeInterval(3600))
        let session = LegacyAccountStoredSession(
            schemaVersion: 1, configuration: configuration, cookie: cookie, snapshot: snapshot, verifiedAt: Date(), organizationID: "7", workspaceID: "9")
        let probe = OfflineLaunch(saved: saved ? session : nil)
        let account = AccountSessionService(
            configuration: nil,
            browser: ColdHistoryBrowser(),
            transport: ColdHistoryTransport(),
            credentials: SavedAccountUnusedCredentials(),
            legacyConfiguration: configuration,
            legacyTransport: probe,
            legacyCredentials: probe)
        PrivateProfileStorage.select(guest)
        let settings = SettingsStore(defaults: PrivateProfileDefaults(guestDefaults: defaults), initializeDesktop: false)
        settings.meetingPIIRedactionRequested = !saved
        settings.meetingPIIRedactionEnabled = false
        if saved {
            PrivateProfileStorage.select(profile)
            settings.selectedSpeechModel = .whisperTiny
            settings.meetingPIIRedactionEnabled = true // Legacy choice without a separate request key.
            PrivateProfileStorage.select(guest)
        }
        let dictionary = MobileWordDictionary(folder: root.appendingPathComponent("Dictionaries"), settings: settings)
        let privacy = PichiTranscriptPrivacyService(modelStore: .init(appFolder: root), beginOrdinaryWork: { try await probe.failPreparation() })
        let services = AppServices(
            store: MeetingSessionStore(rootDirectory: root.appendingPathComponent("Meetings")),
            capture: MobileKioskRecordingTests.SyntheticCapture(),
            settings: settings,
            meetingModelResidency: MeetingModelResidencyCoordinator(),
            accountSession: account,
            privacy: privacy,
            microphoneResolver: { _ in .init(captureDeviceID: "synthetic", displayName: "Synthetic microphone") },
            requiredResources: MobileRequiredResources(prepareSpeech: {}, speakerStore: { _ in nil }),
            wordDictionary: { dictionary })
        addTeardownBlock { @MainActor in
            await probe.release()
            await services.shutdownForTermination()
            await services.privacyActivation.prepareForPrivateProfileTransition()
            PrivateProfileStorage.select(previous)
            if !admitted { PrivateProfileStorage.closeAdmission() }
            defaults.removePersistentDomain(forName: name)
            let domain = AppBrand.storageNamespace + ".private-profile." + profile.id
            UserDefaults(suiteName: domain)?.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: root)
        }
        PrivateProfileStorage.closeAdmission()
        return (services, settings, probe)
        #endif
    }

    /// No network, Keychain or model access. A guest start holds the first request until the UI joins.
    private actor OfflineLaunch: LegacyAccountSessionStoring, LegacyAccountTransporting {
        let saved: LegacyAccountStoredSession?
        private(set) var validations = 0
        private(set) var preparations = 0
        private let gate = AsyncStream<Void>.makeStream()
        init(saved: LegacyAccountStoredSession?) { self.saved = saved }
        func failPreparation() async throws -> UUID? {
            preparations += 1
            if saved == nil { for await _ in gate.stream {} }
            throw MeetingProcessingError.modelUnavailable
        }
        func release() { gate.continuation.finish() }
        func load() -> LegacyAccountStoredSession? { saved }
        func save(_ session: LegacyAccountStoredSession) {}
        func clear() {}
        func restoreSession(_ cookie: LegacyAccountCookie) async throws {}
        func account() throws -> AccountSnapshot {
            validations += 1
            throw LegacyAccountConnectivityFailure.unavailable
        }
        func login(email: String, password: String, captchaToken: String?) throws -> AccountSnapshot { throw AccountError.unconfigured }
        func switchOrganization(_ organizationID: String) throws -> AccountSnapshot { throw AccountError.unconfigured }
        func perform(_ request: URLRequest) throws -> LegacyAccountHTTPResponse { throw AccountError.unconfigured }
        func logout() {}
        func clearSession() {}
        func shutdown() {}
    }

    private final class LaunchWork {
        var checked: [PrivateProfileSnapshot] = []
        var indexed: [PrivateProfileSnapshot] = []
    }

    private func makeRecoveryFixture(holdRecovery: Bool) throws -> (AppServices, HeldStartStore, LaunchWork) {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Synthetic launch regression requires an owned simulator")
        #else
        let name = "LaunchRecovery.\(UUID().uuidString)"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        let previous = PrivateProfileStorage.current, admitted = PrivateProfileStorage.acceptsNewWork
        let first = try PrivateProfileStorage.proposed(context: nil, generation: UUID(), legacyRootDirectory: root)
        PrivateProfileStorage.select(first)
        let store = HeldStartStore(inner: MeetingSessionStore(rootDirectory: root.appendingPathComponent("Meetings")), holdRecovery: holdRecovery)
        let account = AccountSessionService(configuration: nil,
            browser: ColdHistoryBrowser(),
            transport: ColdHistoryTransport(),
            credentials: SavedAccountUnusedCredentials())
        let settings = SettingsStore(defaults: defaults)
        let dictionary = MobileWordDictionary(folder: root.appendingPathComponent("Dictionaries"), settings: settings)
        let work = LaunchWork()
        let required = MobileRequiredResources(prepareSpeech: {
            work.checked.append(PrivateProfileStorage.current)
        }, speakerStore: { _ in nil })
        let services = AppServices(
            store: store,
            settings: settings,
            meetingModelResidency: MeetingModelResidencyCoordinator(),
            accountSession: account,
            requiredResources: required,
            wordDictionary: {
                work.indexed.append(PrivateProfileStorage.current)
                return dictionary
            })
        addTeardownBlock { @MainActor in
            await store.release()
            await services.shutdownForTermination()
            PrivateProfileStorage.select(previous)
            if !admitted { PrivateProfileStorage.closeAdmission() }
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: root)
        }
        return (services, store, work)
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

    // Startup and observer tasks inherit the batch until the last one exits.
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
        private(set) var recoveries: [PrivateProfileSnapshot] = []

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
            recoveries.append(PrivateProfileStorage.current)
            if holdRecovery && !released && gate == nil { await withCheckedContinuation { gate = $0 } }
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
