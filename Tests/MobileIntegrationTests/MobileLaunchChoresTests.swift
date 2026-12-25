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

        init(inner: MeetingSessionStore) { self.inner = inner }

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
        func loadRecoverable() async throws -> [MeetingSession] { try await inner.loadRecoverable() }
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
