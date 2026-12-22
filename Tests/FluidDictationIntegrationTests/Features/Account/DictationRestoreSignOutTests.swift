@testable import FluidVoice_Debug
import Foundation
import XCTest

#if DEBUG
/// Sign-out soon after a recording, while the dictation model still reloads in the background.
@MainActor
final class DictationRestoreSignOutTests: XCTestCase {
    private var previousProfile: PrivateProfileSnapshot?
    private var wasAdmittingWork = true

    override func setUp() async throws {
        try await super.setUp()
        let profile = PrivateProfileStorage.current
        self.previousProfile = profile
        self.wasAdmittingWork = PrivateProfileStorage.acceptsNewWork
        PrivateProfileStorage.select(profile)
    }

    override func tearDown() async throws {
        if let previousProfile { PrivateProfileStorage.select(previousProfile) }
        if !self.wasAdmittingWork { PrivateProfileStorage.closeAdmission() }
        try await super.tearDown()
    }

    func testCancelledRestoreAllowsTheTransitionAndReturnsItsSnapshot() async throws {
        let service = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
        let provider = StalledProvider()
        self.addTeardownBlock { @MainActor in provider.release() }
        try await self.makeResident(provider, in: service)
        try await self.recordMeeting(with: service)
        let isLoading = await self.waitUntil { provider.prepareCalls == 1 }
        XCTAssertTrue(isLoading, "The recording must leave its model reloading in the background")
        XCTAssertFalse(service.canBeginPrivateProfileTransition)

        var returned: MeetingResidentModel?
        var hasReturned = false
        let cancellation = Task {
            returned = await service.cancelDictationModelRestoreAndWait()
            hasReturned = true
        }
        _ = await self.waitUntil { service.isDictationModelRestoreCancelledForTesting || hasReturned }
        XCTAssertFalse(hasReturned, "The call must join the load it cancelled")
        provider.release()
        await cancellation.value

        let model = SettingsStore.shared.selectedSpeechModel.id
        XCTAssertEqual(returned, MeetingResidentModel(id: model, configuration: model))
        XCTAssertTrue(provider.loadWasCancelled)
        XCTAssertFalse(service.hasPendingDictationModelRestoreForTesting)
        XCTAssertTrue(service.canBeginPrivateProfileTransition)
    }

    func testMeetingWithAnUnusedLaunchModelLeavesNoLoadingMark() async throws {
        let service = ASRService(meetingModelResidency: MeetingModelResidencyCoordinator())
        let provider = StalledProvider()
        try await self.makeResident(provider, in: service)
        // A model loaded at launch counts as loading until its first dictation.
        service.isLoadingModel = true
        service.modelPreparationPhase = .loading
        XCTAssertTrue(service.canBeginPrivateProfileTransition)

        // Without its files the restore starts no load, so only the unload can end that state.
        provider.hasFiles = false
        provider.release() // An unexpected load then fails the count below instead of hanging.
        try await self.recordMeeting(with: service)
        await service.waitForDictationModelRestoreForTesting()

        XCTAssertEqual(provider.prepareCalls, 0)
        XCTAssertNil(service.modelPreparationPhase)
        XCTAssertTrue(service.canBeginPrivateProfileTransition)
    }

    func testStopAndSignOutCancelsTheRestoreItsOwnStopStarted() async throws {
        try await self.assertSignOutCancelsTheRestore { await $0.stopPrivateCaptureAndLogout() }
    }

    func testRetriedSignOutCancelsTheRestoreOfAnEndedCapture() async throws {
        try await self.assertSignOutCancelsTheRestore { services in
            await services.privateProfiles.requestCaptureStop()
            await services.retryPrivateProfileCleanupAndLogout()
        }
    }

    func testOrdinarySignOutCancelsTheRestoreOfAnEndedCapture() async throws {
        try await self.assertSignOutCancelsTheRestore { services in
            await services.privateProfiles.requestCaptureStop()
            await services.logout()
        }
    }

    /// Runs the app's own sign-out. An account double notes whether the profile may change at that moment.
    private func assertSignOutCancelsTheRestore(
        _ signOut: @escaping @MainActor (AppServices) async -> Void
    ) async throws {
        let services = AppServices.shared
        let asr = services.asr
        let account = services.accountSession
        // The first read of the account services closes admission until the app restores an account.
        PrivateProfileStorage.select(PrivateProfileStorage.current)
        let isIdle = await self.waitUntil { asr.canBeginPrivateProfileTransition }
        guard isIdle else { return XCTFail("The shared recognizer must be idle before a test borrows it") }

        let provider = StalledProvider()
        let recorder = TransitionRecorder(asr: asr)
        let providers = asr.modelProvidersForTesting
        let modelsExistOnDisk = asr.modelsExistOnDisk
        let captureID = UUID()
        self.addTeardownBlock { @MainActor in
            provider.release()
            await asr.cancelDictationModelRestoreAndWait()
            services.privateProfiles.clearCaptureStopHandler(id: captureID)
            services.accountSession = account
            asr.modelProvidersForTesting = providers
            asr.modelsExistOnDisk = modelsExistOnDisk
            // A test that ended early never unloaded the provider it marked as ready.
            asr.isAsrReady = false
        }
        services.accountSession = AccountSessionService(
            configuration: nil,
            browser: IdleBrowser(),
            transport: IdleTransport(),
            credentials: IdleCredentials(),
            lifecycle: recorder
        )
        // Ending the capture starts the restore. The registered handler also keeps the retry off the history file.
        let isRegistered = services.privateProfiles.installCaptureStopHandler(id: captureID) {
            do {
                try await self.recordMeeting(with: asr)
            } catch {
                return XCTFail("The recording must end normally: \(error)")
            }
            _ = await self.waitUntil { provider.prepareCalls == 1 }
        }
        guard isRegistered else { return XCTFail("Another capture still owns the stop handler") }
        try await self.makeResident(provider, in: asr)

        let signingOut = Task { await signOut(services) }
        // Sign-out joins the stalled load, so release it only after sign-out has reacted.
        _ = await self.waitUntil { asr.isDictationModelRestoreCancelledForTesting || !recorder.allowed.isEmpty }
        provider.release()
        await signingOut.value

        XCTAssertEqual(provider.prepareCalls, 1, "The restore must be loading when sign-out begins")
        XCTAssertTrue(provider.loadWasCancelled)
        XCTAssertEqual(recorder.allowed, [true])
    }

    /// Records the provider as the loaded dictation model. Both sides are ready, so nothing loads.
    private func makeResident(_ provider: StalledProvider, in service: ASRService) async throws {
        service.modelProvidersForTesting[SettingsStore.shared.selectedSpeechModel] = provider
        service.isAsrReady = true
        try await service.ensureAsrReady()
    }

    /// The capture lease lifecycle without audio. Like the app, it also hands the models back after a failed start.
    private func recordMeeting(with service: ASRService) async throws {
        let meeting = try service.acquireExclusiveActivity(.meeting)
        defer { service.releaseExclusiveActivity(meeting) }
        do {
            try await service.suspendDictationModelsForMeetingCapture(meeting)
        } catch {
            await service.finishDictationModelsAfterMeetingCapture(meeting)
            throw error
        }
        await service.finishDictationModelsAfterMeetingCapture(meeting)
    }

    private func waitUntil(_ predicate: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while !predicate(), Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
        return predicate()
    }
}

/// Stalls a background load and never completes one: during an unfinished first setup
/// a loaded speech model starts the download of the text model.
@MainActor private final class StalledProvider: TranscriptionProvider {
    let name = "Stalled restore fixture"
    let isAvailable = true
    let isReady = true
    var hasFiles = true
    private(set) var prepareCalls = 0
    private(set) var loadWasCancelled = false
    private var isReleased = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func prepare(progressHandler: ((ModelPreparationProgress) -> Void)?) async throws {
        self.prepareCalls += 1
        if !self.isReleased {
            // Test runs have no time limit per test: code that waits for this load must fail, not hang the run.
            let limit = Task {
                try await Task.sleep(nanoseconds: 30_000_000_000)
                self.release()
            }
            await withCheckedContinuation { self.waiters.append($0) }
            limit.cancel()
        }
        self.loadWasCancelled = Task.isCancelled
        throw CancellationError()
    }

    func release() {
        self.isReleased = true
        let waiters = self.waiters
        self.waiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func modelsExistOnDisk() -> Bool { self.hasFiles }
    func transcribe(_ samples: [Float]) async throws -> ASRTranscriptionResult {
        ASRTranscriptionResult(text: "", confidence: 0)
    }
}

@MainActor private final class TransitionRecorder: AccountSessionLifecycle {
    let isAccountIsolationReady = true
    private(set) var allowed: [Bool] = []
    private let asr: ASRService

    init(asr: ASRService) { self.asr = asr }
    func transition(from: AccountContext?, to: AccountContext?, generation: UUID) {
        self.allowed.append(self.asr.canBeginPrivateProfileTransition)
    }
}

@MainActor private final class IdleBrowser: AccountBrowserAuthenticating {
    func authenticate(url: URL, callbackScheme: String) throws -> URL { throw AccountError.unconfigured }
    func cancel() {}
}

private actor IdleCredentials: AccountCredentialStoring {
    func load() -> AccountGrant? { nil }
    func save(_ grant: AccountGrant) throws { throw AccountError.unconfigured }
    func clear() {}
}

private struct IdleTransport: AccountTransporting {
    func authorizationURL(state: String, nonce: String, challenge: String) throws -> URL { throw AccountError.unconfigured }
    func exchange(code: String, verifier: String, nonce: String) throws -> AccountTokenResponse { throw AccountError.unconfigured }
    func refresh(_ grant: AccountGrant) throws -> AccountTokenResponse { throw AccountError.unconfigured }
    func account(accessToken: String) throws -> AccountSnapshot { throw AccountError.unconfigured }
    func revoke(refreshToken: String) throws { throw AccountError.unconfigured }
}
#endif
