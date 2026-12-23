import Combine
import Foundation

/// Windows own transient private readers. The profile boundary joins them before replacing sources.
@MainActor protocol PrivateProfileTransitionParticipant: AnyObject {
    func prepareForPrivateProfileTransition() async throws
}

/// A participant holding edits typed just before a switch, such as meeting notes. The boundary
/// saves them while the outgoing profile still admits writes, so they land in the profile that owns them.
@MainActor protocol PrivateProfileTransitionSaving: PrivateProfileTransitionParticipant {
    func saveBeforePrivateProfileTransition() async
}

/// A participant whose work reaches outside the process: a running command, or a folder with copies of private sound.
/// Everything else ends with the process, so a quit asks only these. They cancel that work and wait until it is gone.
@MainActor protocol PrivateProfileOutsideWork: PrivateProfileTransitionParticipant {
    func endOutsideWork() async
}

/// N1's single composition-owned local-data participant. This service stores no auth credentials.
@MainActor final class PrivateProfileService: ObservableObject, AccountSessionLifecycle {
    static let shared = PrivateProfileService()
    static let willConceal = Notification.Name("SettingsStore.privateProfileWillChange")
    @Published private(set) var projectionRevision = UUID()
    @Published private(set) var sourceRevision = UUID()
    @Published private(set) var isTransitioning = false
    @Published private(set) var isPrivateDataVisible = true
    private var installed = false
    private var isTerminating = false
    private var endsWithProcess = false
    private var isBusy: @MainActor () -> Bool = { true }
    private var capturing: @MainActor () -> Bool = { false }
    private var yieldOptionalWork: (@MainActor () async -> Void)?
    private var prepareSources: @MainActor () async throws -> Void = {}
    private var concealSources: @MainActor () async throws -> Void = {}
    private var activateSources: @MainActor (PrivateProfileSnapshot) async throws -> Void = { _ in }
    private var didCommitSources: @MainActor (PrivateProfileSnapshot) -> Void = { _ in }
    private var pendingWrites: [UUID: Task<Void, Never>] = [:]
    private var captureStopHandler: (id: UUID, stop: @MainActor () async -> Void, onQuit: (@MainActor () -> Void)?)?
    private struct WeakParticipant { weak var value: (any PrivateProfileTransitionParticipant)? }
    private var participants: [WeakParticipant] = []

    var isAccountIsolationReady: Bool {
        installed && !isTransitioning && isPrivateDataVisible && !isBusy()
    }

    var isCapturing: Bool { installed && capturing() }

    /// The meeting helper sees only the marker on disk. Repeat there what this launch shows,
    /// because an interrupted transition can have left the previous marker hidden.
    func accountSessionDidRestore() {
        let current = PrivateProfileStorage.current
        guard !isTransitioning, isPrivateDataVisible, current.isReadable else { return }
        try? PrivateProfileStorage.persistAccessMarker(current)
    }

    func accountSessionWillTerminate() { isTerminating = true }

    /// Quitting as a guest hands the data to no one else, and the process may end before the
    /// transition does. An account profile is still hidden.
    private var keepsGuestAccessMarker: Bool { isTerminating && PrivateProfileStorage.current.isGuest }

    /// Called once by the app composition after every concrete private store hook is installed.
    func configure(isBusy: @escaping @MainActor () -> Bool,
                   isCapturing: @escaping @MainActor () -> Bool = { false },
                   prepare: @escaping @MainActor () async throws -> Void,
                   activate: @escaping @MainActor (PrivateProfileSnapshot) async throws -> Void,
                   conceal: @escaping @MainActor () async throws -> Void = {},
                   didCommit: @escaping @MainActor (PrivateProfileSnapshot) -> Void = { _ in },
                   yieldOptionalWork: (@MainActor () async -> Void)? = nil,
                   endsWithProcess: Bool = false) throws {
        guard !installed else { throw AccountError.busy }
        self.endsWithProcess = endsWithProcess
        self.isBusy = isBusy; self.capturing = isCapturing; self.prepareSources = prepare; self.activateSources = activate
        self.concealSources = conceal
        self.didCommitSources = didCommit
        self.yieldOptionalWork = yieldOptionalWork
        installed = true
    }

    func register(_ participant: any PrivateProfileTransitionParticipant) {
        participants.removeAll { $0.value == nil }
        guard !participants.contains(where: { $0.value === participant }) else { return }
        participants.append(.init(value: participant))
    }

    func retainPrivateWrite(_ task: Task<Void, Never>, id: UUID) { pendingWrites[id] = task }
    func finishPrivateWrite(id: UUID) { pendingWrites.removeValue(forKey: id) }
    @discardableResult
    func installCaptureStopHandler(id: UUID, stop: @escaping @MainActor () async -> Void,
                                   onQuit: (@MainActor () -> Void)? = nil) -> Bool {
        guard captureStopHandler == nil || captureStopHandler?.id == id else { return false }
        captureStopHandler = (id, stop, onQuit)
        return true
    }
    func clearCaptureStopHandler(id: UUID) {
        if captureStopHandler?.id == id { captureStopHandler = nil }
    }
    var hasRetainedCaptureStopHandler: Bool { captureStopHandler != nil }
    var captureStopHandlerID: UUID? { captureStopHandler?.id }
    func requestCaptureStop() async { await captureStopHandler?.stop() }
    /// The recording has ended and its text is on the way. The quit does not wait for an answer from the AI.
    func finishStoppedCaptureForQuit() { captureStopHandler?.onQuit?() }
    func requestCaptureStop(id: UUID) async {
        guard let handler = captureStopHandler, handler.id == id else { return }
        await handler.stop()
    }
    private func joinPrivateWrites() async {
        while !pendingWrites.isEmpty {
            for task in Array(pendingWrites.values) { await task.value }
        }
    }

    /// UI can refuse an explicit switch before asking N1 to mutate account/workspace state.
    /// N1's follow-up preflight hook can call this same check, without another account manager.
    func requireTransitionAdmission() throws {
        guard installed, !isTransitioning, isPrivateDataVisible,
              PrivateProfileStorage.acceptsNewWork, !isBusy() else { throw AccountError.busy }
    }

    func transition(from: AccountContext?, to: AccountContext?, generation: UUID) async throws {
        guard installed, !isTransitioning else { throw AccountError.busy }
        if isTerminating, endsWithProcess, to == nil { return await closeForQuit(generation: generation) }
        if let yieldOptionalWork {
            // Background readiness that nobody asked for ends here instead of refusing the change.
            isTransitioning = true
            await yieldOptionalWork()
            isTransitioning = false
        }
        if to != nil { try Task.checkCancellation() }
        if isBusy() {
            if to == nil {
                // Offline logout still clears N1's credentials. Keep the old admitted writer,
                // hide every private projection and require cleanup retry after capture drains.
                isTransitioning = true
                defer { isTransitioning = false }
                await saveBeforeAdmissionCloses()
                PrivateProfileStorage.closeAdmission()
                isPrivateDataVisible = false; projectionRevision = UUID()
                PrivateProfileStorage.conceal(generation: generation)
                NotificationCenter.default.post(name: Self.willConceal, object: nil)
                try await joinConcealedOperations(generation: generation)
            }
            throw AccountError.busy
        }
        let next = try PrivateProfileStorage.proposed(context: to, generation: generation)
        isTransitioning = true; isPrivateDataVisible = false; projectionRevision = UUID()
        await saveBeforeAdmissionCloses()
        PrivateProfileStorage.closeAdmission()
        do {
            PrivateProfileStorage.conceal(generation: generation)
            NotificationCenter.default.post(name: Self.willConceal, object: nil)
            var firstFailure: (any Error)?
            do { try await joinConcealedOperations(generation: generation) }
            catch { firstFailure = error }
            // Concrete source cleanup owns private workers outside the window registry.
            // Join those too before returning an earlier marker or participant failure.
            do { try await prepareSources() }
            catch { if firstFailure == nil { firstFailure = error } }
            if let firstFailure { throw firstFailure }
            guard !isBusy() else { throw AccountError.busy }
            PrivateProfileStorage.conceal(generation: generation)
            await PrivateProfileMeetingStore.shared.finishProfileTransition()
            PrivateProfileStorage.clearStoreCaches()
            PrivateProfileObjectCache.removeAll()
            captureStopHandler = nil
            if to != nil { try Task.checkCancellation() }
            try Self.prepareDirectory(next.rootDirectory)
            PrivateProfileStorage.select(next)
            PrivateProfileStorage.closeAdmission()
            try await activateSources(next)
            if to != nil { try Task.checkCancellation() }
            try PrivateProfileStorage.persistAccessMarker(next)
            PrivateProfileStorage.select(next)
            isPrivateDataVisible = true; projectionRevision = UUID(); sourceRevision = UUID(); isTransitioning = false
            self.didCommitSources(next)
        } catch {
            // No fallback to another account. Failed cleanup leaves private reads concealed
            // until N1 performs its explicit joined guest rollback/logout cleanup retry.
            PrivateProfileStorage.conceal(generation: generation)
            isPrivateDataVisible = false; isTransitioning = false
            if !keepsGuestAccessMarker { try? PrivateProfileStorage.persistAccessMarker(PrivateProfileStorage.current) }
            throw error
        }
    }

    /// No profile follows a quit, so its readers end with the process instead of being joined one by one.
    /// Only what writes is finished, and the profile stays readable in memory: a concealed one has no log.
    private func closeForQuit(generation: UUID) async {
        isTransitioning = true
        await saveBeforeAdmissionCloses()
        PrivateProfileStorage.closeAdmission()
        try? persistHiddenMarker(generation: generation)
        await joinPrivateWrites()
    }

    /// Side by side, so an owner that does not answer keeps no other from cleaning up.
    func endOutsideWorkBeforeQuit() async {
        let owners = participants.compactMap { $0.value as? any PrivateProfileOutsideWork }
        let ending = owners.map { owner in Task { await owner.endOutsideWork() } }
        for task in ending { await task.value }
    }

    /// Edits typed just before the switch belong to the outgoing profile. A cleanup retry after a
    /// busy logout finds admission already closed, so there is nothing it may still save.
    private func saveBeforeAdmissionCloses() async {
        guard PrivateProfileStorage.acceptsNewWork else { return }
        for participant in participants.compactMap({ $0.value as? any PrivateProfileTransitionSaving }) {
            await participant.saveBeforePrivateProfileTransition()
        }
    }

    /// A failed marker or reader cannot let the credential owner return before other admitted
    /// work has joined. Preserve the first failure and leave the old scope concealed for retry.
    private func joinConcealedOperations(generation: UUID) async throws {
        var firstFailure: (any Error)?
        do { try persistHiddenMarker(generation: generation) }
        catch { firstFailure = error }
        // Retire private readers/transfers even when an admitted recorder must remain alive.
        // Capture-sensitive source retirement is still reserved for the quiescent path.
        do { try await concealSources() }
        catch { if firstFailure == nil { firstFailure = error } }
        await joinPrivateWrites()
        for participant in participants.compactMap(\.value) {
            do { try await participant.prepareForPrivateProfileTransition() }
            catch { if firstFailure == nil { firstFailure = error } }
        }
        if let firstFailure { throw firstFailure }
    }

    private func persistHiddenMarker(generation: UUID) throws {
        guard !keepsGuestAccessMarker else { return }
        let profile = PrivateProfileStorage.current
        try PrivateProfileStorage.persistAccessMarker(.init(id: profile.id, context: profile.context,
            generation: generation, rootDirectory: profile.rootDirectory,
            legacyRootDirectory: profile.legacyRootDirectory, isReadable: false))
    }

    private static func prepareDirectory(_ url: URL) throws {
        let manager = FileManager.default
        if manager.fileExists(atPath: url.path) {
            let attributes = try manager.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw AccountError.isolationRequired }
        } else {
            try manager.createDirectory(at: url, withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: 0o700)])
        }
        try manager.setAttributes([.posixPermissions: NSNumber(value: 0o700)], ofItemAtPath: url.path)
        #if os(iOS)
        try manager.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
        #endif
    }
}
