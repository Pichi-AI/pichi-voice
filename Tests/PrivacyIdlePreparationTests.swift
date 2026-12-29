import Foundation

private actor Loader {
    var ready = false
    var installed = true
    var loads = 0
    var installedChecks = 0
    var explicitInstallations = 0
    var unloads = 0
    var active = 0
    var maximumActive = 0
    var failNext = false
    private var blocked: Bool
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(blocked: Bool = false, installed: Bool = true) {
        self.blocked = blocked; self.installed = installed
    }
    func load(installedOnly: Bool) async throws -> Bool {
        installedChecks += 1
        if installedOnly && !installed { return false }
        if !installed { explicitInstallations += 1; installed = true }
        loads += 1; active += 1; maximumActive = max(maximumActive, active)
        defer { active -= 1 }
        if blocked { await withCheckedContinuation { waiters.append($0) } }
        if failNext { failNext = false; throw URLError(.cannotOpenFile) }
        // Deliberately ignores cancellation, as a native model load may do.
        ready = true
        return true
    }
    func unblock() {
        blocked = false
        let pending = waiters; waiters = []
        pending.forEach { $0.resume() }
    }
    func unload() { ready = false; unloads += 1 }
    func markFailure() { failNext = true }
    func counts() -> (loads: Int, unloads: Int, installs: Int, active: Int, maximum: Int) {
        (loads, unloads, explicitInstallations, active, maximumActive)
    }
}

private actor Completion {
    var finished = false
    func finish() { finished = true }
}

/// Suspends exactly one readiness call after it has captured the runtime's Boolean.
/// This exposes an unload that fully finishes while that stale snapshot is in flight.
private actor ReadinessSnapshotGate {
    private var shouldHold = false
    private var continuation: CheckedContinuation<Void, Never>?
    var isHolding: Bool { continuation != nil }
    func arm() { shouldHold = true }
    func snapshot(_ ready: Bool) async -> Bool {
        if shouldHold {
            shouldHold = false
            await withCheckedContinuation { continuation = $0 }
        }
        return ready
    }
    func resume() { let prior = continuation; continuation = nil; prior?.resume() }
}

@MainActor final class IdleSceneRestoreProbe {
    var entered = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async { entered = true; await withCheckedContinuation { continuation = $0 } }
    func finish() { continuation?.resume(); continuation = nil }
}
@MainActor final class IdleSceneCoordinatorProbe {
    let restore = IdleSceneRestoreProbe()
    var hasPendingStart = false
    var isRecording = false
    var isProcessing = false
    var isQuiescent = true
    private(set) var sweeps = 0
    func ensureRestored() async { await restore.wait() }
    func sweepExpiredAudio() async { sweeps += 1 }
}
/// The words a recording corrects with, read before the first one starts.
@MainActor final class IdleSceneWordDictionaryProbe {
    private(set) var reads = 0
    var active: IdleSceneWordDictionaryProbe { self }
    func prepared() async -> Int { reads += 1; return reads }
}
@MainActor final class IdleScenePrivacyActivationProbe {
    var restores = 0
    func restore() { restores += 1 }
}
@MainActor final class IdleSceneRequiredResourcesProbe {
    var requests = 0
    /// Set while the look at the model files takes its time.
    var check: IdleSceneRestoreProbe?
    private(set) var isPreparing = false
    func prepare(modelID: String) async throws {
        requests += 1
        isPreparing = true
        await check?.wait()
        isPreparing = false
    }
}
@MainActor final class IdleSceneCloudProbe {
    var sceneEvents: [Bool] = []
    func notifySceneActive(_ active: Bool) async { sceneEvents.append(active) }
}
struct IdleSceneSettingsProbe {
    struct Value { let rawValue: String }
    struct RecordingDefaults { let languageCode: String? = "ru" }
    let selectedSpeechModel = Value(rawValue: "synthetic-model")
    let meetingTranscriptionBackendID = Value(rawValue: "synthetic-backend")
    let meetingRecordingDefaults = RecordingDefaults()
    let meetingPIIRedactionEnabled = true
    var meetingSpeakerLabelsEnabled = true
    let meetingSaveAudio = false
    enum SpeakerMode: String { case streaming }
    enum Mode { case inRoom }
    func meetingSpeakerProcessingMode(for _: Mode) -> SpeakerMode { .streaming }
}
@MainActor final class IdleSceneASRProbe {
    enum Activity { case meeting, other }
    var activeExclusiveActivity: Activity?
    var hasActiveModelPreparation = false
    var supportsPreparedProviderAdoption = true
    var idleModelResidency: UUID?
}
@MainActor final class IdleSceneResidencyProbe {
    var isExclusive = false
    var hasOrdinaryOperations = false
}
struct IdleScenePrivacyProbe {
    let checkpointIdentity: String? = "synthetic-privacy"
}
nonisolated final class MeetingTimelineTrace: Sendable {
    static let enabled = false
    static let shared: MeetingTimelineTrace? = nil
    func record(_ event: String, fields: [String: String]) {}
}
/// The Local API answers other apps differently while Pichi is off the screen.
@MainActor final class IdleSceneLocalAPIProbe {
    private(set) var sceneEvents: [Bool] = []
    /// Set while a link of another app is being answered.
    var link: IdleSceneRestoreProbe?
    func setSceneActive(_ active: Bool) { sceneEvents.append(active) }
    func waitForLinks() async { await link?.wait(); link = nil }
}
/// Observe the native owner's lifecycle boundary without loading Core ML in this executable.
@MainActor final class IdleSpeakerPreparationProbe {
    private(set) var keepFile: [Bool] = []
    func retire(keepFile: Bool = false) async { self.keepFile.append(keepFile) }
}
@MainActor final class IdleSceneHostProbe {
    let meetingSessionCoordinator = IdleSceneCoordinatorProbe()
    let privacyActivation = IdleScenePrivacyActivationProbe()
    let requiredResources = IdleSceneRequiredResourcesProbe()
    let cloudPublication: IdleSceneCloudProbe? = IdleSceneCloudProbe()
    let localAPI: IdleSceneLocalAPIProbe? = IdleSceneLocalAPIProbe()
    let asr = IdleSceneASRProbe()
    let meetingModelResidency = IdleSceneResidencyProbe()
    let transcriptPrivacy = IdleScenePrivacyProbe()
    var settings = IdleSceneSettingsProbe()
    let speakerPreparation: IdleSpeakerPreparationProbe? = IdleSpeakerPreparationProbe()
    let words = IdleSceneWordDictionaryProbe()
    var wordDictionary: () -> IdleSceneWordDictionaryProbe { { self.words } }
    var launchChores: Task<Void, Never>?
    var owesModelCheck = false
    var requiredPreparationTask: Task<Void, Never>?
    var isUIReady = false
    var isTerminating = false
    var hasRestoredInitialState = false
    var hasRestoredAccount = false
    var accountRestorationAllowed = true
    var isSceneActive = false
    var preparations = 0
    var releases = 0
    var isPreparingIdleResources: Bool { requiredResources.isPreparing }
    var idleResourceRevision = UUID()
    var lastIdleDecision: [String: String]?
    lazy var controller = MeetingIdlePreparationController<UUID>(prepare: { [weak self] in
        await MainActor.run { self?.preparations += 1 }
        return UUID()
    }, release: { [weak self] _ in await MainActor.run { self?.releases += 1 } })
    var idlePreparation: MeetingIdlePreparationController<UUID> { controller }
    // Authentication and encrypted persistence are independent tested services.
    // This explicit boundary controls only whether they admitted private startup.
    func restoreAccountBeforePrivateUI() async { hasRestoredAccount = accountRestorationAllowed }
    func observeIdleResourceStores() {}
}

@main
struct PrivacyIdlePreparationTests {
    private static var assertions = 0
    private static func check(_ condition: Bool, _ message: String) {
        assertions += 1
        precondition(condition, message)
    }
    private static func owner(_ loader: Loader) -> PichiPrivacyPreparationOwner {
        PichiPrivacyPreparationOwner(isReady: { await loader.ready },
            load: { installedOnly, _ in try await loader.load(installedOnly: installedOnly) },
            unload: { await loader.unload() })
    }
    private static func until(_ condition: () async -> Bool) async {
        for _ in 0..<20_000 {
            if await condition() { return }
            await Task.yield()
        }
        preconditionFailure("A bounded asynchronous test did not reach its checkpoint")
    }
    private static func settle() async { for _ in 0..<100 { await Task.yield() } }
    private static func cancelled<T>(_ task: Task<T, Error>) async {
        do { _ = try await task.value; preconditionFailure("Expected cancellation") }
        catch { check(error is CancellationError, "Cancellation must remain explicit") }
    }
    @MainActor
    private static func controller(_ owner: PichiPrivacyPreparationOwner) -> MeetingIdlePreparationController<PichiPrivacyPreparationOwner.IdleToken> {
        .init(prepare: { try await owner.prepareInstalledForIdle() }, release: { await owner.releaseIdle($0) })
    }
    @MainActor
    private static func input(active: Bool = true, identity: String = "a1/one", recording: Bool = false,
                              otherWork: Bool = false, enabled: Bool = true) -> MeetingIdlePreparationController<PichiPrivacyPreparationOwner.IdleToken>.Input {
        .init(isSceneActive: active, isUIReady: true, preparationEnabled: enabled,
              configurationIdentity: identity, hasRecordingActivity: recording, hasOtherModelWork: otherWork)
    }

    @MainActor
    static func main() async throws {
        let originalProfile = PrivateProfileStorage.current
        defer { PrivateProfileStorage.select(originalProfile) }
        // Execute the extracted mobile decisions, including the optional speaker owner.
        do {
            let host = IdleSceneHostProbe()
            await host.setSceneActive(true)
            check(host.speakerPreparation?.keepFile == [], "The active scene keeps its speaker work")
            host.meetingSessionCoordinator.isRecording = true
            await host.setSceneActive(false)
            check(host.speakerPreparation?.keepFile == [], "An admitted recording keeps its speaker work")
            host.meetingSessionCoordinator.isRecording = false
            await host.setSceneActive(false)
            check(host.speakerPreparation?.keepFile == [true], "The inactive scene keeps only the reusable file")
            host.settings.meetingSpeakerLabelsEnabled = false
            await host.setSceneActive(true)
            check(host.speakerPreparation?.keepFile == [true, false], "Disabling speaker labels also retires the file")
            await host.controller.shutdown()
        }
        // The initial view task captures an inactive phase while restore is suspended.
        // A later actual foreground event must remain authoritative after restore joins.
        // Both host methods and the task's service calls are extracted from MobileApp.
        do {
            let host = IdleSceneHostProbe()
            let initial = Task { await runInitialMobileTask(services: host, capturedSceneActive: false) }
            await until { await MainActor.run { host.meetingSessionCoordinator.restore.entered } }
            await host.setSceneActive(true)
            host.meetingSessionCoordinator.restore.finish()
            await initial.value
            check(host.isSceneActive, "An initial task's captured inactive scene cannot overwrite a newer active event")
            await until { await MainActor.run { host.preparations == 1 } }
            check(mobileSceneUsesInitialCallback, "One scene callback must supply both initial and later phases")
            check(host.hasRestoredInitialState && host.preparations == 1, "Foreground preparation starts once after restoration joins")
            check(host.localAPI?.sceneEvents == host.cloudPublication?.sceneEvents,
                  "the Local API learns of the screen together with the cloud owner")
            check(host.hasRestoredAccount && host.cloudPublication?.sceneEvents == [true],
                "The actual scene callback retains account readiness and notifies the cloud boundary")
            await host.launchChores?.value
            await host.requiredPreparationTask?.value
            check(host.words.reads == 1 && host.meetingSessionCoordinator.sweeps == 1 && host.requiredResources.requests == 1
                && host.preparations == 1, "The chores of a launch run once and repeat no preparation")
            await host.controller.shutdown()
        }
        // A link of another app that opened Pichi goes ahead of everything a launch can do later.
        do {
            let host = IdleSceneHostProbe(), link = IdleSceneRestoreProbe()
            host.localAPI?.link = link
            await host.setSceneActive(true)
            let initial = Task { await host.signalUIReady() }
            await until { await MainActor.run { host.meetingSessionCoordinator.restore.entered } }
            host.meetingSessionCoordinator.restore.finish()
            await initial.value
            await until { await MainActor.run { link.entered } }
            await settle()
            check(host.hasRestoredInitialState && host.words.reads == 0 && host.meetingSessionCoordinator.sweeps == 0
                && host.requiredResources.requests == 0, "The history, the words and the models wait for the link")
            link.finish()
            await host.launchChores?.value
            await host.requiredPreparationTask?.value
            check(host.words.reads == 1 && host.meetingSessionCoordinator.sweeps == 1 && host.requiredResources.requests == 1,
                "The chores follow once the link is answered")
            await host.controller.shutdown()
        }
        // The look at the model files counts as other work on the model and lets a prepared one go.
        // Prepared before it, the model would be loaded twice at every ordinary launch.
        do {
            let host = IdleSceneHostProbe(), files = IdleSceneRestoreProbe()
            host.requiredResources.check = files
            await host.setSceneActive(true)
            let initial = Task { await host.signalUIReady() }
            await until { await MainActor.run { host.meetingSessionCoordinator.restore.entered } }
            host.meetingSessionCoordinator.restore.finish()
            await initial.value
            await until { await MainActor.run { files.entered } }
            // The stores report every step of the look, and each report asks for the preparation again.
            await host.setSceneActive(true)
            await settle()
            check(host.preparations == 0, "Nothing is prepared before a launch has looked at the model files")
            files.finish()
            await host.requiredPreparationTask?.value
            await until { await MainActor.run { host.preparations == 1 } }
            await host.setSceneActive(true)
            await settle()
            check(host.preparations == 1 && host.releases == 0, "The model is prepared once, right after that look")
            await host.controller.shutdown()
        }
        // A launch that never gets to its look, because another profile was opened, must not hold the next one.
        do {
            let host = IdleSceneHostProbe(), link = IdleSceneRestoreProbe()
            host.localAPI?.link = link
            await host.setSceneActive(true)
            let initial = Task { await host.signalUIReady() }
            await until { await MainActor.run { host.meetingSessionCoordinator.restore.entered } }
            host.meetingSessionCoordinator.restore.finish()
            await initial.value
            await until { await MainActor.run { link.entered } }
            PrivateProfileStorage.select(try PrivateProfileStorage.proposed(context: nil, generation: UUID()))
            link.finish()
            await host.launchChores?.value
            check(host.requiredResources.requests == 0, "The chores of a closed profile end")
            await until { await MainActor.run { host.preparations == 1 } }
            check(host.preparations == 1, "The next profile gets its prepared model")
            await host.controller.shutdown()
            PrivateProfileStorage.select(originalProfile)
        }
        // Private startup must stay closed if account restoration is unavailable.
        do {
            let host = IdleSceneHostProbe()
            host.accountRestorationAllowed = false
            await host.setSceneActive(true)
            await host.signalUIReady()
            await settle()
            check(!host.meetingSessionCoordinator.restore.entered && !host.hasRestoredInitialState
                && host.preparations == 0 && host.launchChores == nil && host.requiredResources.requests == 0,
                "Unrestored account cannot read meetings or start model preparation")
            await host.controller.shutdown()
        }
        do {
            PrivateProfileStorage.closeAdmission()
            let host = IdleSceneHostProbe()
            await host.setSceneActive(true)
            await host.signalUIReady()
            await settle()
            check(host.hasRestoredAccount && !host.meetingSessionCoordinator.restore.entered
                && !host.hasRestoredInitialState && host.preparations == 0,
                "Closed private-profile admission prevents initial local restoration and idle work")
            await host.controller.shutdown()
            PrivateProfileStorage.select(originalProfile)
        }
        do {
            let host = IdleSceneHostProbe()
            host.meetingModelResidency.hasOrdinaryOperations = true
            await host.setSceneActive(true)
            let initial = Task { await host.signalUIReady() }
            await until { await MainActor.run { host.meetingSessionCoordinator.restore.entered } }
            host.meetingSessionCoordinator.restore.finish()
            await initial.value
            await host.launchChores?.value
            await host.requiredPreparationTask?.value
            await settle()
            check(host.hasRestoredInitialState && host.preparations == 0,
                "The composition's owned ordinary-operation state blocks idle preparation")
            host.meetingModelResidency.hasOrdinaryOperations = false
            await host.setSceneActive(true)
            await until { await MainActor.run { host.preparations == 1 } }
            check(host.preparations == 1, "Releasing owned residency admits exactly one optional preparation")
            await host.controller.shutdown()
        }
        do {
            let host = IdleSceneHostProbe()
            await host.setSceneActive(true)
            let initial = Task { await host.signalUIReady() }
            await until { await MainActor.run { host.meetingSessionCoordinator.restore.entered } }
            let replacement = try PrivateProfileStorage.proposed(context: nil, generation: UUID())
            PrivateProfileStorage.select(replacement)
            host.meetingSessionCoordinator.restore.finish()
            await initial.value
            await settle()
            check(!host.hasRestoredInitialState && host.privacyActivation.restores == 0
                && host.preparations == 0 && host.requiredResources.requests == 0,
                "A restore completing for an old profile cannot admit preparation for its replacement")
            await host.controller.shutdown()
            PrivateProfileStorage.select(originalProfile)
        }
        // Readiness is a resource-generation snapshot, not a promise that remains true
        // after an owner-controlled unload completes while the callback is suspended.
        do {
            let loader = Loader(), gate = ReadinessSnapshotGate()
            let owner = PichiPrivacyPreparationOwner(isReady: { await gate.snapshot(loader.ready) },
                load: { installedOnly, _ in try await loader.load(installedOnly: installedOnly) },
                unload: { await loader.unload() })
            let token = try await owner.prepareInstalledForIdle()!
            await gate.arm()
            let recording = Task { try await owner.prepare() }
            await until { await gate.isHolding }
            await owner.releaseIdle(token)
            check(await !loader.ready, "The regression must actually unload the old idle resource")
            await gate.resume(); try await recording.value
            let ready = await loader.ready, c = await loader.counts()
            check(ready && c.loads == 2, "Record must reject a stale true snapshot and reload the current resource")
            try await owner.unload()
        }
        do {
            let loader = Loader(), gate = ReadinessSnapshotGate()
            let owner = PichiPrivacyPreparationOwner(isReady: { await gate.snapshot(loader.ready) },
                load: { installedOnly, _ in try await loader.load(installedOnly: installedOnly) },
                unload: { await loader.unload() })
            let token = try await owner.prepareInstalledForIdle()!
            await gate.arm()
            let replacement = Task { try await owner.prepareInstalledForIdle() }
            await until { await gate.isHolding }
            await owner.releaseIdle(token)
            await gate.resume()
            guard let nextToken = try await replacement.value else { preconditionFailure("Idle must recheck the retired readiness generation") }
            check(await loader.counts().loads == 2, "Installed-only readiness cannot accept a retired true snapshot")
            await owner.releaseIdle(nextToken)
        }
        do {
            let loader = Loader(), gate = ReadinessSnapshotGate()
            let owner = PichiPrivacyPreparationOwner(isReady: { await gate.snapshot(loader.ready) },
                load: { installedOnly, _ in try await loader.load(installedOnly: installedOnly) },
                unload: { await loader.unload() })
            await gate.arm()
            let idle = Task { try await owner.prepareInstalledForIdle() }
            await until { await gate.isHolding }
            try await owner.prepare()
            await gate.resume()
            let token = try await idle.value, c = await loader.counts()
            check(token == nil && c.loads == 1, "A stale false snapshot cannot reload an already adopted resource")
            try await owner.unload()
        }
        // A completed warm resource is transferred, never reopened or unloaded by an old token.
        do {
            let loader = Loader(), owner = owner(loader)
            let token = try await owner.prepareInstalledForIdle()!
            try await owner.prepare()
            await owner.releaseIdle(token)
            let c = await loader.counts()
            check(c.loads == 1 && c.unloads == 0 && c.installs == 0, "Ready adoption must keep the same loaded model")
            try await owner.unload()
        }
        // Recording and Settings can join an in-flight idle load; the cancelled idle waiter
        // has no authority to cancel or unload their adopted operation.
        do {
            let loader = Loader(blocked: true), owner = owner(loader)
            let idle = Task { try await owner.prepareInstalledForIdle() }
            await until { await loader.counts().active == 1 }
            let recording = Task { try await owner.prepare() }
            let settings = Task { try await owner.prepare() }
            await settle()
            idle.cancel()
            await loader.unblock()
            try await recording.value; try await settings.value
            await cancelled(idle)
            let c = await loader.counts()
            check(c.loads == 1 && c.unloads == 0, "One actual load must serve idle, Record and Settings")
            try await owner.unload()
        }
        // Cancelling one Settings waiter cannot cancel a concurrent recording waiter.
        do {
            let loader = Loader(blocked: true), owner = owner(loader)
            let settings = Task { try await owner.prepare() }
            await until { await loader.counts().active == 1 }
            let recording = Task { try await owner.prepare() }
            await settle()
            settings.cancel()
            await loader.unblock()
            try await recording.value
            await cancelled(settings)
            let c = await loader.counts()
            check(c.loads == 1 && c.unloads == 0, "A cancelled waiter must preserve the other caller's ready model")
            try await owner.unload()
        }
        // Idle cancellation joins even a non-cooperative native load and releases its late result.
        do {
            let loader = Loader(blocked: true), owner = owner(loader), completion = Completion()
            let idle = Task { () throws -> PichiPrivacyPreparationOwner.IdleToken? in
                defer { Task { await completion.finish() } }
                return try await owner.prepareInstalledForIdle()
            }
            await until { await loader.counts().active == 1 }
            idle.cancel(); await settle()
            check(await !completion.finished, "Cancellation must wait for the actual model call")
            await loader.unblock(); await cancelled(idle)
            let c = await loader.counts()
            let ready = await loader.ready
            check(c.active == 0 && c.unloads == 1 && !ready, "An unadopted late result must be released")
            try await owner.prepare()
            check(await loader.counts().loads == 2, "Ordinary preparation must remain retryable after idle cancellation")
            try await owner.unload()
        }
        // An absent artifact never downloads at launch, while an explicit service call keeps
        // the existing installation behavior.
        do {
            let loader = Loader(installed: false), owner = owner(loader)
            let token = try await owner.prepareInstalledForIdle()
            let c = await loader.counts()
            check(token == nil && c.loads == 0 && c.installs == 0, "Idle work must never install a missing model")
            try await owner.prepare()
            check(await loader.counts().installs == 1, "Explicit preparation still owns installation")
            try await owner.unload()
        }
        do {
            let loader = Loader(blocked: true), owner = owner(loader)
            let explicit = Task { try await owner.prepare() }
            await until { await loader.counts().active == 1 }
            explicit.cancel(); await settle(); await loader.unblock()
            await cancelled(explicit)
            let c = await loader.counts()
            check(c.unloads == 1 && c.active == 0, "A sole cancelled explicit waiter must release a late successful load")
        }
        do {
            let loader = Loader(blocked: true), owner = owner(loader)
            let idle = Task { try await owner.prepareInstalledForIdle() }
            await until { await loader.counts().active == 1 }
            idle.cancel(); await settle()
            let explicit = Task { try await owner.prepare() }
            await loader.unblock()
            await cancelled(idle); try await explicit.value
            let c = await loader.counts()
            check(c.loads == 2 && c.unloads == 1 && c.maximum == 1,
                "Record must join a cancelled idle drain, then use its ordinary retry path")
            try await owner.unload()
        }
        do {
            let loader = Loader(), owner = owner(loader)
            await loader.markFailure()
            do { _ = try await owner.prepareInstalledForIdle(); preconditionFailure("Expected fake model error") }
            catch { check(error is URLError, "Optional preparation preserves the original failure") }
            try await owner.prepare()
            check(await loader.counts().loads == 2, "An idle failure cannot poison the ordinary recording path")
            try await owner.unload()
        }
        // Profile admission can reopen without a scene change or a different model ID.
        do {
            var openings = 0, retirements = 0
            let controller = MeetingIdlePreparationController<UUID>(prepare: {
                await MainActor.run { openings += 1 }
                return UUID()
            }, release: { _ in await MainActor.run { retirements += 1 } })
            func admission(_ ready: Bool) -> MeetingIdlePreparationController<UUID>.Input {
                .init(
                    isSceneActive: true,
                    isUIReady: ready,
                    preparationEnabled: true,
                    configurationIdentity: "a1/one",
                    hasRecordingActivity: false,
                    hasOtherModelWork: false
                )
            }
            await controller.update(admission(true))
            await until { await MainActor.run { openings == 1 } }
            await controller.update(admission(false))
            check(retirements == 1, "Concealment must release the previous profile's warm model")
            await controller.update(admission(true))
            await until { await MainActor.run { openings == 2 } }
            check(openings == 2, "Restoring the same selection must give the new profile its own preparation")
            await controller.update(admission(true))
            await settle()
            check(openings == 2, "Ordinary readiness events must not duplicate the restored load")
            await controller.didReceiveMemoryWarning()
            await controller.update(admission(false))
            await controller.update(admission(true))
            await settle()
            check(openings == 2 && retirements == 2, "Admission reopening must not reset a memory warning")
            await controller.shutdown()
        }
        // Foreground lifecycle and memory warning release only an idle-owned resource.
        do {
            let loader = Loader(), owner = owner(loader), controller = controller(owner)
            await controller.update(input())
            await until { await loader.ready }
            await settle()
            await controller.didReceiveMemoryWarning()
            check(await !loader.ready, "A memory warning releases idle residency")
            await controller.update(input())
            check(await loader.counts().loads == 1, "A memory warning must not immediately trigger another warmup")
            await controller.update(input(active: false))
            await controller.update(input())
            await until { await loader.counts().loads == 2 }
            await controller.update(input(active: false))
            check(await !loader.ready, "Background retirement must join and release idle work")
        }
        // Record keeps the owned load, then adopts it through the existing service operation.
        do {
            let loader = Loader(blocked: true), owner = owner(loader), controller = controller(owner)
            await controller.update(input())
            await until { await loader.counts().active == 1 }
            await controller.update(input(recording: true))
            let recording = Task { try await owner.prepare() }
            await settle(); await loader.unblock(); try await recording.value
            await controller.update(input(active: false, recording: true))
            let c = await loader.counts()
            let ready = await loader.ready
            check(c.loads == 1 && c.unloads == 0 && ready, "Background cannot unload Record's adopted model")
            try await owner.unload()
        }
        // Configuration changes retire and join the prior owner before a replacement starts.
        do {
            let loader = Loader(blocked: true), owner = owner(loader), controller = controller(owner)
            await controller.update(input())
            await until { await loader.counts().active == 1 }
            let change = Task { await controller.update(input(identity: "a1/two")) }
            await settle()
            check(await loader.counts().loads == 1, "A replacement cannot overlap an unjoined load")
            await loader.unblock(); await change.value
            await until { await loader.counts().loads == 2 }
            check(await loader.counts().maximum == 1, "Native privacy loads must stay serial across configuration changes")
            await controller.update(input(active: false, identity: "a1/two"))
        }
        // Other model work wins. Returning to idle allows one new optional preparation.
        do {
            let loader = Loader(), owner = owner(loader), controller = controller(owner)
            await controller.update(input(otherWork: true)); await settle()
            check(await loader.counts().loads == 0, "Other model operations must block new idle work")
            await controller.update(input())
            await until { await loader.ready }; await settle()
            await controller.update(input(otherWork: true))
            check(await !loader.ready, "Other model work retires an unadopted idle model")
            await controller.update(input())
            await until { await loader.counts().loads == 2 }
            await controller.update(input(active: false))
        }
        // A resource operation can complete without a scene/configuration change. Retry
        // once for that explicit event, never by polling or repeatedly observing the same input.
        do {
            var installed = false, attempts = 0, releases = 0
            let controller = MeetingIdlePreparationController<UUID>(prepare: {
                await MainActor.run { attempts += 1; return installed ? UUID() : nil }
            }, release: { _ in await MainActor.run { releases += 1 } })
            var state = MeetingIdlePreparationController<UUID>.Input(isSceneActive: true, isUIReady: true,
                preparationEnabled: true, configurationIdentity: "same-exact-config",
                hasRecordingActivity: false, hasOtherModelWork: false, resourceRevision: UUID())
            await controller.update(state)
            await until { await MainActor.run { attempts == 1 } }
            await controller.update(state); await settle()
            check(attempts == 1, "Missing assets cannot start a warmup polling loop")
            installed = true; state.resourceRevision = UUID()
            await controller.update(state)
            await until { await MainActor.run { attempts == 2 } }
            await settle(); await controller.shutdown()
            check(attempts == 2 && releases == 1, "An installed event retries the same configuration once and shutdown joins its token")
            await controller.update(state); await settle()
            check(attempts == 2, "Shutdown cannot restart optional preparation")
        }
        print("Privacy idle preparation tests passed: \(assertions) ownership and lifecycle assertions")
    }
}
