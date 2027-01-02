import AppKit
import ApplicationServices
import AVFoundation
import CoreAudio
import Darwin
import Foundation
import PichiCallObservation
import os

// MARK: - Protocols (unit-testable via fakes; no CoreAudio/AX/NSWorkspace in tests)

@MainActor
protocol MeetingClockProviding: AnyObject {
    func now() -> Date
}

@MainActor
final class SystemClock: MeetingClockProviding {
    func now() -> Date {
        Date()
    }
}

nonisolated enum WorkspaceEventKind: Equatable {
    case launched
    case terminated
    case activated
}

nonisolated struct WorkspaceEvent: Equatable {
    var kind: WorkspaceEventKind
    var bundleIdentifier: String
    var processID: Int32
}

@MainActor
protocol WorkspaceEventsProviding: AnyObject {
    var onEvent: ((WorkspaceEvent) -> Void)? { get set }
    /// `isRegistryApp` selects which already-running apps get backfilled as armed (never prompted)
    /// candidates at startup.
    func start(isRegistryApp: @escaping (String) -> Bool, onBackfill: @escaping ([WorkspaceEvent]) -> Void)
    func stop()
    /// The app in front right now; nil when unknown (tests) or when no app is frontmost.
    var frontmostProcessID: Int32? { get }
    func observePendingJoin(processID: Int32?, changed: @escaping @MainActor () -> Void)
}

extension WorkspaceEventsProviding {
    func observePendingJoin(processID: Int32?, changed: @escaping @MainActor () -> Void) {}

    var frontmostProcessID: Int32? {
        nil
    }
}

nonisolated struct MicActivityEdge: Equatable {
    /// true = device went from silent to in-use (0→1); false = the reverse.
    var isActive: Bool
}

@MainActor
protocol MicActivitySignalProviding: AnyObject {
    var onEdge: ((MicActivityEdge) -> Void)? { get set }
    func start()
    func stop()
}

@MainActor
protocol MeetingProcessInputObserving: AnyObject {
    func start(_ changed: @escaping @MainActor @Sendable () -> Void)
    func stop()
}

@MainActor
protocol AudioProcessActivityProviding: AnyObject {
    var inputEvents: (any MeetingProcessInputObserving)? { get }
    func snapshot() async -> AudioProcessActivitySnapshot
    /// One replaceable wakeup. A released slot never supplies the result of the old read.
    func retryWhenAvailable(_ wake: (@MainActor () -> Void)?)
}

extension AudioProcessActivityProviding {
    var inputEvents: (any MeetingProcessInputObserving)? { nil }
    func retryWhenAvailable(_ wake: (@MainActor () -> Void)?) { wake?() }
}

nonisolated struct AudioProcessDescriptor: Equatable {
    var processID: Int32
    var bundleIdentifier: String?
    var executablePath: String?
    var isInputRunning: Bool
    var isOutputRunning: Bool
}

nonisolated struct MeetingProcessOwner: Equatable {
    var processID: Int32
    var bundleIdentifier: String
    var bundlePath: String
}

nonisolated struct AudioProcessActivitySnapshot: Equatable {
    enum QueryState: Equatable { case valid, unknown }
    var processes: [AudioProcessDescriptor]
    var owners: [MeetingProcessOwner]
    var queryState: QueryState
    /// Pre-resolved off the UI and HAL queues. Tests and other providers can supply raw descriptors.
    var ownerActivity: [Int32: Bool]?
    var ambiguousOwners: Set<Int32> = []
}

/// Maps HAL process objects to the registered application that owns them. Native meeting apps by
/// default; browsers only when asked, to read whether a browser still holds the microphone. Bundle IDs from
/// HAL are advisory: helpers frequently report their own (or stale) IDs. Ownership is accepted
/// only when the live executable is contained in the owning app bundle after symlink resolution.
/// Ambiguous, missing, or malformed data is deliberately rejected.
nonisolated enum MeetingAudioProcessResolver {
    // nil means unavailable; an empty result means available with no values.
    // swiftlint:disable discouraged_optional_collection
    static func activeOwnerInputByPID(
        snapshot: AudioProcessActivitySnapshot,
        owning isOwner: (String) -> Bool = MeetingAppRegistry.isNativeMeetingApp(bundleIdentifier:)
    ) -> [Int32: Bool]? {
        // swiftlint:enable discouraged_optional_collection
        let resolved = self.resolvingOwners(snapshot)
        guard resolved.queryState == .valid, let activity = resolved.ownerActivity else { return nil }
        var filtered = [Int32: Bool]()
        for owner in resolved.owners where isOwner(owner.bundleIdentifier) {
            guard !resolved.ambiguousOwners.contains(owner.processID) else { return nil }
            filtered[owner.processID] = activity[owner.processID]
        }
        return filtered
    }

    struct ProcessIdentity: Equatable {
        let pid: Int32
        let parent: Int32
        let startedMicros: UInt64
        let executable: String
    }

    typealias IdentityReader = (Int32, MeetingProcessOwner?) -> ProcessIdentity?

    static func resolvingOwners(
        _ snapshot: AudioProcessActivitySnapshot,
        sampledAtMicros: UInt64 = 0,
        identity: IdentityReader? = nil
    ) -> AudioProcessActivitySnapshot {
        guard snapshot.queryState == .valid, snapshot.ownerActivity == nil else { return snapshot }
        var resolved = snapshot
        var matches: [Int32: Bool] = [:]
        var paths: [String: String] = [:]
        for process in snapshot.processes where process.isInputRunning || process.isOutputRunning {
            guard let path = canonicalPath(process.executablePath), process.processID > 0 else {
                resolved.queryState = .unknown
                return resolved
            }
            let candidates = snapshot.owners.filter { owner in
                guard owner.processID > 0,
                      let ownerPath = paths[owner.bundlePath] ?? canonicalPath(owner.bundlePath),
                      ownerPath.hasSuffix(".app") else { return false }
                paths[owner.bundlePath] = ownerPath
                guard path.hasPrefix(ownerPath + "/Contents/") else { return false }
                // The owner list is built from live NSRunningApplication instances; requiring a
                // positive PID prevents stale/placeholder identities from matching.
                return true
            }
            guard var owner = candidates.first else { continue }
            if candidates.count > 1 {
                guard let identity, let root = paths[owner.bundlePath],
                      let verified = self.browserOwner(
                          process: process,
                          path: path,
                          root: root,
                          candidates: candidates,
                          sampledAtMicros: sampledAtMicros,
                          identity: identity
                      )
                else {
                    resolved.ambiguousOwners.formUnion(candidates.map(\.processID))
                    continue
                }
                owner = verified
            }
            matches[owner.processID] = (matches[owner.processID] ?? false) || process.isInputRunning
        }
        for pid in resolved.ambiguousOwners { matches[pid] = nil }
        resolved.ownerActivity = matches
        return resolved
    }

    /// Multiple browser instances can run from one bundle. Only a verified
    /// PID or a chain of in-bundle audio helpers may select one instance.
    /// Do not remove the other owners: PWA admission still needs a unique parent.
    private static func browserOwner(
        process: AudioProcessDescriptor,
        path: String,
        root: String,
        candidates: [MeetingProcessOwner],
        sampledAtMicros: UInt64,
        identity: IdentityReader
    ) -> MeetingProcessOwner? {
        guard candidates.count <= 8, let first = candidates.first,
              MeetingAppRegistry.browserBundleIdentifiers.contains(first.bundleIdentifier),
              candidates.allSatisfy({ $0.bundleIdentifier == first.bundleIdentifier && canonicalPath($0.bundlePath) == root }),
              Set(candidates.map(\.processID)).count == candidates.count else { return nil }
        let owners = Dictionary(uniqueKeysWithValues: candidates.map { ($0.processID, $0) })
        var records: [Int32: ProcessIdentity] = [:]
        func read(_ pid: Int32) -> ProcessIdentity? {
            if let existing = records[pid] { return existing }
            guard pid > 1, let value = identity(pid, owners[pid]), value.pid == pid,
                  value.startedMicros > 0, value.startedMicros <= sampledAtMicros,
                  value.executable.hasPrefix("/") else { return nil }
            records[pid] = value
            return value
        }
        // Validate the whole set. Losing an instance during a read cannot
        // turn an ambiguous sample into proof that another browser is idle.
        guard owners.keys.allSatisfy({ read($0) != nil }) else { return nil }
        var pid = process.processID
        var visited: Set<Int32> = []
        var childStarted = sampledAtMicros
        for _ in 0...4 {
            guard visited.insert(pid).inserted, let node = read(pid),
                  node.startedMicros <= childStarted else { return nil }
            if pid == process.processID, canonicalPath(node.executable) != path { return nil }
            if let owner = owners[pid] {
                // An updated browser's original executable may have been moved.
                // Use its live application identity and proven ancestry, never
                // a name match or focus. Confirm all process generations again.
                guard !visited.contains(node.parent), owners[node.parent] == nil,
                      records.allSatisfy({ identity($0.key, owners[$0.key]) == $0.value }) else { return nil }
                return owner
            }
            guard let helper = canonicalPath(node.executable), helper.hasPrefix(root + "/Contents/") else { return nil }
            childStarted = node.startedMicros
            pid = node.parent
        }
        return nil
    }

    private static func canonicalPath(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        guard path.hasPrefix("/") else { return nil }
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
        return url.path.hasPrefix("/") ? url.path : nil
    }
}

nonisolated struct WindowSnapshot: Equatable {
    var processID: Int32
    var windowID: UInt32
    /// Never logged — window titles are PII (repo invariant).
    var title: String?
    var layer: Int
    var communicationCallState: CommunicationCallState? = nil
    var isOnScreen = true
    var corroboratedByAX = false
}

nonisolated struct MeetingGenericCallMatch: Equatable, Sendable {
    let windowID: UInt32
    let documentID: Int?
    /// Observed toolbar state only. This is not permission to admit microphone audio.
    var microphoneState: CommunicationMicrophoneState = .indeterminate
    var participantCount: Int?

    func sameCall(as other: Self?) -> Bool {
        guard let other else { return false }
        return windowID == other.windowID && documentID == other.documentID
    }
}

/// Readiness is deliberately separate from meeting identity. A busy recorder is not a setup
/// problem and must remain silent; an idle, confirmed meeting may still safely offer setup.
nonisolated enum DetectionPreflightState: Equatable {
    case ready
    case busy
    case needsSetup(DetectionSetupReason)
}

nonisolated enum DetectionSetupReason: String, Equatable {
    case screenRecording
    case microphone
    case noInputDevice
    case storage
}

@MainActor
protocol WindowSnapshotProviding: AnyObject {
    func connectedWindow(processID: Int32, bundleIdentifier: String, browser: Bool, allowWeb: Bool) async -> MeetingGenericCallMatch?
    /// `.optionAll` + `excludeDesktopElements`, NOT `.optionOnScreenOnly` — a minimized meeting
    /// window must not fail confirmation. Only windows owned by `interestPIDs` are returned.
    func snapshot(interestPIDs: Set<Int32>) async -> [WindowSnapshot]
    /// Optional AX enrichment for redacted CG titles. Implementations must bound the AX call.
    func titles(processID: Int32) async -> [String]
}

nonisolated struct BrowserTabURL: Equatable {
    var host: String
    var path: String
    var callState: MeetingBrowserCallState = .unknown
    var communicationCallState: CommunicationCallState? = nil
    var communicationModuleID: String? = nil
    /// Positive, current control evidence, independent of which browser window has focus.
    var verifiedWindowID: UInt32?
}

extension BrowserTabURL {
    /// Call controls can prove connection on a single-page app's home URL (Teams Live /v2/).
    /// A bare URL still has to match the existing meeting-path rules.
    nonisolated func hasLiveMeetingEvidence(bundleIdentifier: String) -> Bool {
        guard self.callState != .ended else { return false }
        if self.communicationCallState == .inCall, let moduleID = self.communicationModuleID,
           let registration = MeetingCommunicationModuleHost.snapshot.registration(id: moduleID),
           registration.module.matches(bundleIdentifier: bundleIdentifier, documentURL: "https://" + self.host + self.path) {
            return true
        }
        return MeetingInCallURLMatcher.isInCallURL(host: self.host, path: self.path)
    }
}

/// Optional Chrome observations are hints for a prompt. No media, URLs or permission to unmute.
nonisolated struct MeetingBrowserSignal: Decodable, Equatable {
    enum Phase: String, Decodable { case connected, lobby, unknown, ended }
    enum Mute: String, Decodable { case muted, unmuted, unknown }
    enum Share: String, Decodable { case active, inactive, unknown }
    let version: Int
    let provider: String
    let session: UUID
    let sequence: Int
    let phase: Phase
    let mute: Mute
    let sharing: Share
    let participants: Int?
    let activeSpeakers: Int?
    var roomTag: String? = nil

    var key: String { "page:" + self.session.uuidString }

    /// A short-lived comparison key. No URL, controls, or roster are kept by the episode.
    nonisolated struct Room: Equatable {
        let session: UUID
        let provider: String
        let tag: String?
    }

    var room: Room { Room(session: self.session, provider: self.provider, tag: self.version == 2 ? self.roomTag : nil) }
}

nonisolated enum MeetingBrowserEvidence: Equatable {
    case absent, ambiguous, connected(MeetingBrowserSignal)
}

/// A broad manual recording has no PID yet. Only negative evidence is
/// available until audio and the current call are independently attributed.
nonisolated enum MeetingBrowserEndRestriction: Equatable {
    case ambiguous
    case page(pid: Int32, room: MeetingBrowserSignal.Room)
}

@MainActor
protocol MeetingBrowserSignalListening: AnyObject {
    func start(_ changed: @escaping @MainActor () -> Void)
    func stop()
    func forget(_ pid: Int32)
    func evidence(for pid: Int32) -> MeetingBrowserEvidence
    func endRestriction() -> MeetingBrowserEndRestriction?
    func ended(_ room: MeetingBrowserSignal.Room, pid: Int32) -> Bool
    func matchesRoom(_ room: MeetingBrowserSignal.Room, document: String) -> Bool?
}

@MainActor
protocol BrowserTabReading: AnyObject {
    var signalSource: (any MeetingBrowserSignalListening)? { get }
    /// nil = unreadable or the circuit breaker tripped — callers must fail closed (no prompt).
    func frontmostTabURL(bundleIdentifier: String, processID: Int32) async -> BrowserTabURL?
    func inputOwnerTab(bundleIdentifier: String, processID: Int32) async -> BrowserTabURL?
    func focusUnavailable(bundleIdentifier: String, processID: Int32) -> Bool
}

extension BrowserTabReading {
    var signalSource: (any MeetingBrowserSignalListening)? { nil }
    func focusUnavailable(bundleIdentifier: String, processID: Int32) -> Bool { false }
    func inputOwnerTab(bundleIdentifier: String, processID: Int32) async -> BrowserTabURL? {
        await frontmostTabURL(bundleIdentifier: bundleIdentifier, processID: processID)
    }
}

/// Our own recording/dictation/preview state, read without materializing the meeting coordinator.
@MainActor
protocol DetectionActivityGate: AnyObject {
    var isIdle: Bool { get }
    /// Re-checked immediately before showing the prompt and atomically before Start.
    func preflightPasses() -> Bool
    func preflightState() -> DetectionPreflightState
}

extension WindowSnapshotProviding {
    func connectedWindow(processID: Int32, bundleIdentifier: String, browser: Bool, allowWeb: Bool) async -> MeetingGenericCallMatch? { nil }

    func titles(processID: Int32) async -> [String] {
        []
    }
}

extension DetectionActivityGate {
    func preflightState() -> DetectionPreflightState {
        guard self.isIdle else { return .busy }
        return self.preflightPasses() ? .ready : .needsSetup(.screenRecording)
    }
}

// MARK: - Live implementations

extension MeetingBrowserSignals {
    func matchesRoom(_ room: MeetingBrowserSignal.Room, document: String) -> Bool? {
        room.matches(document: document)
    }
}

extension MeetingProcessInputEvents: MeetingProcessInputObserving {}

@MainActor
final class WorkspaceEventsMonitor: WorkspaceEventsProviding {
    var onEvent: ((WorkspaceEvent) -> Void)?
    var frontmostProcessID: Int32? {
        NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    private var observers: [NSObjectProtocol] = []
    private let pendingJoin = MeetingPendingJoinFocus()

    func observePendingJoin(processID: Int32?, changed: @escaping @MainActor () -> Void) {
        self.pendingJoin.observe(processID: processID, changed: changed)
    }

    func start(isRegistryApp: @escaping (String) -> Bool, onBackfill: @escaping ([WorkspaceEvent]) -> Void) {
        self.stop()
        let center = NSWorkspace.shared.notificationCenter
        let workspace = NSWorkspace.shared

        self.observers = [
            center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
                self?.forward(.launched, note: note)
            },
            center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                self?.forward(.terminated, note: note)
            },
            center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                self?.forward(.activated, note: note)
            },
        ]

        let backfill: [WorkspaceEvent] = workspace.runningApplications.compactMap { app in
            guard let bundleIdentifier = app.bundleIdentifier, isRegistryApp(bundleIdentifier) else { return nil }
            return WorkspaceEvent(kind: .launched, bundleIdentifier: bundleIdentifier, processID: app.processIdentifier)
        }
        if !backfill.isEmpty { onBackfill(backfill) }
    }

    func stop() {
        self.pendingJoin.stop()
        let center = NSWorkspace.shared.notificationCenter
        for observer in self.observers {
            center.removeObserver(observer)
        }
        self.observers = []
    }

    private func forward(_ kind: WorkspaceEventKind, note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let bundleIdentifier = app.bundleIdentifier
        else { return }
        self.onEvent?(WorkspaceEvent(kind: kind, bundleIdentifier: bundleIdentifier, processID: app.processIdentifier))
    }
}

/// Listens for `kAudioDevicePropertyDeviceIsRunningSomewhere` on every input device, re-enumerating
/// on `kAudioHardwarePropertyDevices` changes. HAL delivers listener callbacks off-main; the
/// `DispatchQueue.main.async` wrapper mirrors ASRService's device-listener trampoline
/// (deadlock-avoidance precedent) rather than acting synchronously inside the HAL callback.
@MainActor
final class CoreAudioMicActivitySignal: MicActivitySignalProviding {
    /// The same off-main HAL operations as the hardware observer. Keep the scheduling
    /// boundary injectable so a failed or late registration needs no real microphone.
    @MainActor
    struct Hardware {
        typealias Listener = @MainActor (
            AudioObjectID, AudioObjectPropertyAddress, @escaping AudioObjectPropertyListenerBlock
        ) async -> OSStatus
        var add: Listener = AudioTopologyListenerExecution.add
        var remove: Listener = AudioTopologyListenerExecution.remove
        var devices: @MainActor () async -> [AudioDevice.Device] = {
            await AudioTopologyListenerExecution.perform { AudioDevice.listInputDevices() }
        }
        var running: @MainActor (AudioObjectID) async -> Bool? = { id in
            await AudioTopologyListenerExecution.perform { CoreAudioMicActivitySignal.queryIsRunningSomewhere(id) }
        }
        var wait: @MainActor (Int) async throws -> Void = { try await Task.sleep(for: .milliseconds($0)) }
    }

    // All three properties use the global scope and main element. A HAL error
    // does not release the listener. Keep its exact block until removal succeeds.
    private struct Property: Hashable {
        let id: AudioObjectID
        let selector: AudioObjectPropertySelector
    }

    private var serviceEpoch: UInt64 = 0
    private var installing = Set<Property>()
    private var removals: [Property: Task<Void, Never>] = [:]
    private var remaining: [Property: AudioObjectPropertyListenerBlock] = [:]

    private func install(
        _ id: AudioObjectID, _ address: AudioObjectPropertyAddress,
        _ token: @escaping AudioObjectPropertyListenerBlock, generation: UInt64
    ) async -> OSStatus {
        let key = Property(id: id, selector: address.mSelector)
        guard self.installing.insert(key).inserted else { return kAudioHardwareUnspecifiedError }
        defer { self.installing.remove(key) }
        await self.removals[key]?.value
        guard self.isCurrent(generation) else { return kAudioHardwareUnspecifiedError }
        if let old = self.remaining[key] {
            // One further attempt per normal registration retry, with its backoff.
            let status = await self.hardware.remove(id, address, old)
            guard AudioTopologyListenerExecution.isBenignRemovalStatus(status) else { return status }
            self.remaining[key] = nil
            guard self.isCurrent(generation) else { return kAudioHardwareUnspecifiedError }
        }
        return await self.hardware.add(id, address, token)
    }

    private func retire(_ id: AudioObjectID, _ address: AudioObjectPropertyAddress, _ token: @escaping AudioObjectPropertyListenerBlock) {
        let key = Property(id: id, selector: address.mSelector)
        let service = self.serviceEpoch
        self.removals[key] = Task { @MainActor in
            defer { self.removals[key] = nil }
            // Stop has no background polling. Bound the cleanup and keep a failed
            // token for the next registration of this property.
            for delay in [0, 0, 80, 160] {
                if delay > 0 { try? await self.hardware.wait(delay) }
                guard self.serviceEpoch == service else { return }
                let status = await self.hardware.remove(id, address, token)
                if AudioTopologyListenerExecution.isBenignRemovalStatus(status) { return }
            }
            if self.serviceEpoch == service { self.remaining[key] = token }
        }
    }

    private let hardware: Hardware
    private var retry: Task<Void, Never>?
    private var retryAttempt = 0
    private var pendingReads: [AudioObjectID: Task<Void, Never>] = [:]

    convenience init() { self.init(hardware: Hardware()) }

    init(hardware: Hardware) {
        self.hardware = hardware
    }

    private struct ListenerIdentity: Equatable {
        let deviceID: AudioObjectID
        let uid: String
        let listenerEpoch: UInt64
        let lifecycleGeneration: UInt64
    }

    private struct Registration: @unchecked Sendable {
        let identity: ListenerIdentity
        let token: AudioObjectPropertyListenerBlock
    }

    var onEdge: ((MicActivityEdge) -> Void)?

    private var deviceListToken: AudioObjectPropertyListenerBlock?
    private var serviceRestartedToken: AudioObjectPropertyListenerBlock?
    private var perDeviceTokens: [AudioObjectID: Registration] = [:]
    private var lastKnownRunning: [AudioObjectID: Bool] = [:]
    private var desiredUIDs: [AudioObjectID: String] = [:]
    private var started = false
    private var lifecycleGeneration: UInt64 = 0
    private var reconciliationEpoch: UInt64 = 0
    private var listenerEpoch: UInt64 = 0

    func start() {
        guard !self.started else { return }
        self.started = true
        self.lifecycleGeneration &+= 1
        let generation = self.lifecycleGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.bootstrap(generation: generation)
        }
    }

    func stop() {
        guard self.started else { return }
        self.cancelRetry()
        self.started = false
        self.lifecycleGeneration &+= 1
        self.reconciliationEpoch &+= 1
        let deviceListToken = self.deviceListToken
        let serviceRestartedToken = self.serviceRestartedToken
        let registrations = Array(self.perDeviceTokens.values)
        self.deviceListToken = nil
        self.serviceRestartedToken = nil
        self.perDeviceTokens = [:]
        self.lastKnownRunning = [:]
        self.desiredUIDs = [:]
        if let deviceListToken {
            self.retire(AudioObjectID(kAudioObjectSystemObject), Self.devicesAddress, deviceListToken)
        }
        if let serviceRestartedToken {
            self.retire(AudioObjectID(kAudioObjectSystemObject), Self.serviceRestartedAddress, serviceRestartedToken)
        }
        for registration in registrations {
            self.retire(registration.identity.deviceID, Self.runningSomewhereAddress, registration.token)
        }
    }

    private nonisolated static var devicesAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private nonisolated static var runningSomewhereAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private nonisolated static var serviceRestartedAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyServiceRestarted,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private func bootstrap(generation: UInt64) async {
        guard self.isCurrent(generation) else { return }
        if self.deviceListToken == nil {
            guard await self.registerDeviceListListener(generation: generation) else {
                if self.isCurrent(generation) { self.retryMissingListeners(generation: generation) }
                return
            }
            self.retryAttempt = 0
        }
        await self.resyncMonitoredDevices(generation: generation)
    }

    private func cancelRetry() {
        for read in self.pendingReads.values { read.cancel() }
        self.pendingReads = [:]
        self.retry?.cancel()
        self.retry = nil
        self.retryAttempt = 0
    }

    /// Keep successful registrations. A device notification can preempt this delay,
    /// but a broken driver must not make us reinstall listeners four times a second.
    private func retryMissingListeners(generation: UInt64) {
        guard self.retry == nil else { return }
        let delays = [250, 250, 250, 500, 1_000, 2_000, 4_000, 8_000]
        let delay = delays[self.retryAttempt]
        self.retryAttempt = min(self.retryAttempt + 1, delays.count - 1)
        self.retry = Task { @MainActor [weak self, wait = self.hardware.wait] in
            do { try await wait(delay) } catch { return }
            guard !Task.isCancelled, let self, self.isCurrent(generation) else { return }
            self.retry = nil
            await self.bootstrap(generation: generation)
        }
    }

    private func registerDeviceListListener(generation: UInt64) async -> Bool {
        let address = Self.devicesAddress
        let token: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            #if DEBUG
            AudioTopologyDiagnostics.record(
                .callbackBegin,
                owner: .meetingDetector,
                objectID: AudioObjectID(kAudioObjectSystemObject),
                selector: kAudioHardwarePropertyDevices,
                scope: kAudioObjectPropertyScopeGlobal,
                element: kAudioObjectPropertyElementMain,
                queueRole: .mainDelivery
            )
            defer { AudioTopologyDiagnostics.record(
                .callbackEnd,
                owner: .meetingDetector,
                objectID: AudioObjectID(kAudioObjectSystemObject),
                selector: kAudioHardwarePropertyDevices,
                scope: kAudioObjectPropertyScopeGlobal,
                element: kAudioObjectPropertyElementMain,
                queueRole: .mainDelivery
            ) }
            #endif
            guard let signal = self else { return }
            MeetingMicrophoneEventExecution.afterHALCallback {
                Task { @MainActor in
                    await signal.resyncMonitoredDevices(generation: generation, replaceAll: true)
                }
            }
        }
        if self.serviceRestartedToken == nil {
            let restartedToken: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let signal = self else { return }
                MeetingMicrophoneEventExecution.afterHALCallback {
                    Task { @MainActor in
                        await signal.handleServiceRestart(generation: generation)
                    }
                }
            }
            // Restart protection must exist before any other token can be invalidated by coreaudiod.
            let restartedStatus = await self.install(
                AudioObjectID(kAudioObjectSystemObject), Self.serviceRestartedAddress, restartedToken, generation: generation
            )
            if restartedStatus == noErr, self.isCurrent(generation) {
                self.serviceRestartedToken = restartedToken
            } else {
                if restartedStatus == noErr {
                    self.retire(AudioObjectID(kAudioObjectSystemObject), Self.serviceRestartedAddress, restartedToken)
                }
                return false
            }
        }

        #if DEBUG
        AudioTopologyDiagnostics.record(
            .listenerAddBegin,
            owner: .meetingDetector,
            objectID: AudioObjectID(kAudioObjectSystemObject),
            selector: address.mSelector,
            scope: address.mScope,
            element: address.mElement,
            queueRole: .dedicatedControl,
            phase: .listener
        )
        #endif
        let status = await self.install(AudioObjectID(kAudioObjectSystemObject), address, token, generation: generation)
        #if DEBUG
        AudioTopologyDiagnostics.record(
            .listenerAddEnd,
            owner: .meetingDetector,
            objectID: AudioObjectID(kAudioObjectSystemObject),
            selector: address.mSelector,
            scope: address.mScope,
            element: address.mElement,
            queueRole: .dedicatedControl,
            phase: .listener,
            status: status
        )
        #endif
        if status == noErr, self.isCurrent(generation) {
            self.deviceListToken = token
            return true
        }
        if status == noErr {
            self.retire(AudioObjectID(kAudioObjectSystemObject), address, token)
        }
        return false
    }

    private func resyncMonitoredDevices(generation: UInt64, replaceAll: Bool = false) async {
        guard self.isCurrent(generation) else { return }
        self.reconciliationEpoch &+= 1
        let reconciliation = self.reconciliationEpoch
        if replaceAll {
            // A topology event invalidates the old identities *before* enumeration
            // can suspend. Both ID and UID can already belong to the next device.
            guard self.deviceListToken != nil else { return }
            self.cancelRetry()
            let obsolete = self.perDeviceTokens.values
            self.perDeviceTokens = [:]
            for registration in obsolete {
                self.retire(registration.identity.deviceID, Self.runningSomewhereAddress, registration.token)
            }
            guard self.isCurrent(generation), self.reconciliationEpoch == reconciliation else { return }
        }
        let devices = await self.hardware.devices()
        guard self.isCurrent(generation), self.reconciliationEpoch == reconciliation else { return }

        let desired = Dictionary(devices.map { ($0.id, $0.uid) }, uniquingKeysWith: { first, _ in first })
        // A change to another device can race a failed read. Carry only an
        // observed busy state for the same device into the new baseline. Never
        // count a previously idle or newly connected input as a new call.
        self.lastKnownRunning = self.lastKnownRunning.filter { id, active in
            self.perDeviceTokens[id] != nil || (active && desired[id] != nil && desired[id] == self.desiredUIDs[id])
        }
        self.desiredUIDs = desired
        let obsolete = self.perDeviceTokens.values.filter {
            desired[$0.identity.deviceID] != $0.identity.uid
        }
        for registration in obsolete {
            self.pendingReads.removeValue(forKey: registration.identity.deviceID)?.cancel()
            self.perDeviceTokens[registration.identity.deviceID] = nil
            self.lastKnownRunning[registration.identity.deviceID] = nil
        }
        for registration in obsolete {
            self.retire(registration.identity.deviceID, Self.runningSomewhereAddress, registration.token)
        }
        guard self.isCurrent(generation), self.reconciliationEpoch == reconciliation else { return }

        var attempted = Set<AudioObjectID>()
        for device in devices where self.perDeviceTokens[device.id] == nil && attempted.insert(device.id).inserted {
            guard self.isCurrent(generation), self.reconciliationEpoch == reconciliation else { return }
            // Re-establish a baseline on every attempt. Activity that predates
            // registration cannot be attributed to the foreground app now.
            let initialRunning = await self.hardware.running(device.id)
            guard self.isCurrent(generation), self.reconciliationEpoch == reconciliation,
                  self.desiredUIDs[device.id] == device.uid, self.perDeviceTokens[device.id] == nil
            else { return }
            self.listenerEpoch &+= 1
            let identity = ListenerIdentity(
                deviceID: device.id,
                uid: device.uid,
                listenerEpoch: self.listenerEpoch,
                lifecycleGeneration: generation
            )
            let token: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                #if DEBUG
                AudioTopologyDiagnostics.record(
                    .callbackBegin,
                    owner: .meetingDetector,
                    objectID: device.id,
                    selector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                    scope: kAudioObjectPropertyScopeGlobal,
                    element: kAudioObjectPropertyElementMain,
                    queueRole: .mainDelivery
                )
                defer { AudioTopologyDiagnostics.record(
                    .callbackEnd,
                    owner: .meetingDetector,
                    objectID: device.id,
                    selector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                    scope: kAudioObjectPropertyScopeGlobal,
                    element: kAudioObjectPropertyElementMain,
                    queueRole: .mainDelivery
                ) }
                #endif
                guard let signal = self else { return }
                MeetingMicrophoneEventExecution.afterHALCallback {
                    Task { @MainActor in
                        await signal.handleRunningSomewhereChanged(identity: identity)
                    }
                }
            }
            #if DEBUG
            AudioTopologyDiagnostics.record(
                .listenerAddBegin,
                owner: .meetingDetector,
                objectID: device.id,
                selector: Self.runningSomewhereAddress.mSelector,
                scope: Self.runningSomewhereAddress.mScope,
                element: Self.runningSomewhereAddress.mElement,
                queueRole: .dedicatedControl,
                phase: .listener
            )
            #endif
            let status = await self.install(device.id, Self.runningSomewhereAddress, token, generation: generation)
            #if DEBUG
            AudioTopologyDiagnostics.record(
                .listenerAddEnd,
                owner: .meetingDetector,
                objectID: device.id,
                selector: Self.runningSomewhereAddress.mSelector,
                scope: Self.runningSomewhereAddress.mScope,
                element: Self.runningSomewhereAddress.mElement,
                queueRole: .dedicatedControl,
                phase: .listener,
                status: status
            )
            #endif
            guard status == noErr else { continue }
            guard self.isCurrent(generation), self.reconciliationEpoch == reconciliation,
                  self.desiredUIDs[device.id] == device.uid, self.perDeviceTokens[device.id] == nil
            else {
                self.retire(device.id, Self.runningSomewhereAddress, token)
                return
            }
            self.perDeviceTokens[device.id] = Registration(identity: identity, token: token)
            let wasActive = self.lastKnownRunning[device.id] == true
            self.lastKnownRunning[device.id] = initialRunning ?? self.lastKnownRunning[device.id]
            if wasActive, initialRunning == false {
                self.onEdge?(MicActivityEdge(isActive: false))
            }

            // Closes the callback-before-token-commit window: re-read after ownership is visible.
            await self.handleRunningSomewhereChanged(identity: identity)
        }
        guard self.isCurrent(generation), self.reconciliationEpoch == reconciliation else { return }
        if self.perDeviceTokens.count < desired.count {
            self.retryMissingListeners(generation: generation)
        } else {
            self.retryAttempt = 0
        }
    }

    private func handleRunningSomewhereChanged(identity: ListenerIdentity, attempt: Int = 0) async {
        guard self.isCurrent(identity.lifecycleGeneration),
              self.perDeviceTokens[identity.deviceID]?.identity == identity
        else { return }
        let isRunning = await self.hardware.running(identity.deviceID)
        guard self.isCurrent(identity.lifecycleGeneration),
              self.perDeviceTokens[identity.deviceID]?.identity == identity
        else { return }
        guard let isRunning else {
            // HAL can send just one notification. Retry a transient failure without
            // changing the last known state or reinstalling any device listener.
            let id = identity.deviceID
            guard self.pendingReads[id] == nil, attempt < 3 else { return }
            self.pendingReads[id] = Task { @MainActor [weak self, wait = self.hardware.wait] in
                do { try await wait(80 * (attempt + 1)) } catch { return }
                guard !Task.isCancelled, let self else { return }
                self.pendingReads[id] = nil
                await self.handleRunningSomewhereChanged(identity: identity, attempt: attempt + 1)
            }
            return
        }
        self.pendingReads.removeValue(forKey: identity.deviceID)?.cancel()
        let wasRunning = self.lastKnownRunning[identity.deviceID]
        self.lastKnownRunning[identity.deviceID] = isRunning
        guard let wasRunning, isRunning != wasRunning else { return }
        self.onEdge?(MicActivityEdge(isActive: isRunning))
    }

    private nonisolated static func queryIsRunningSomewhere(_ deviceID: AudioObjectID) -> Bool? {
        var address = Self.runningSomewhereAddress
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        #if DEBUG
        AudioTopologyDiagnostics.record(
            .halQueryBegin,
            owner: .meetingDetector,
            objectID: deviceID,
            selector: address.mSelector,
            scope: address.mScope,
            element: address.mElement,
            queueRole: .dedicatedControl,
            phase: .listener
        )
        #endif
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value)
        #if DEBUG
        AudioTopologyDiagnostics.record(
            .halQueryEnd,
            owner: .meetingDetector,
            objectID: deviceID,
            selector: address.mSelector,
            scope: address.mScope,
            element: address.mElement,
            queueRole: .dedicatedControl,
            phase: .listener,
            status: status
        )
        #endif
        guard status == noErr, size == MemoryLayout<UInt32>.size else { return nil }
        return value != 0
    }

    private func isCurrent(_ generation: UInt64) -> Bool {
        self.started && self.lifecycleGeneration == generation
    }

    private func handleServiceRestart(generation: UInt64) async {
        guard self.isCurrent(generation) else { return }
        // coreaudiod discarded these registrations. Drop ownership without attempting removal,
        // invalidate every callback/query, then build one fresh listener set.
        self.lifecycleGeneration &+= 1
        self.reconciliationEpoch &+= 1
        self.serviceEpoch &+= 1
        self.remaining = [:]
        self.cancelRetry()
        let replacementGeneration = self.lifecycleGeneration
        self.deviceListToken = nil
        self.serviceRestartedToken = nil
        self.perDeviceTokens = [:]
        self.lastKnownRunning = [:]
        self.desiredUIDs = [:]
        await self.bootstrap(generation: replacementGeneration)
    }
}

@MainActor
final class CoreAudioProcessActivityProvider: AudioProcessActivityProviding {
    let inputEvents: (any MeetingProcessInputObserving)? = MeetingProcessInputEvents(observeOutput: { $0 == "us.zoom.xos" })
    // LaunchServices may block while reading NSRunningApplication properties.
    // Keep it away from both MainActor and the audio topology control queue.
    private nonisolated static let ownerQueue = DispatchQueue(label: "com.fluidvoice.meeting-process-owners", qos: .utility)
    private let readOwners: (@Sendable () -> [MeetingProcessOwner])?
    private let readActivity: @Sendable ([MeetingProcessOwner]) -> AudioProcessActivitySnapshot

    private let resolveOwners: (@Sendable (AudioProcessActivitySnapshot) -> AudioProcessActivitySnapshot)?
    private let timeout: Duration
    private let timing: (@MainActor (String, Double) -> Void)?
    private var inFlight = false
    private var retry: (@MainActor () -> Void)?
    private var busyReads = 0
    private var lastDelayReport: ContinuousClock.Instant?
    private let reportDelay: @MainActor (String) -> Void
    private static let unknown = AudioProcessActivitySnapshot(processes: [], owners: [], queryState: .unknown)

    init(
        readOwners: (@Sendable () -> [MeetingProcessOwner])? = nil,
        readActivity: @escaping @Sendable ([MeetingProcessOwner]) -> AudioProcessActivitySnapshot = CoreAudioProcessActivityProvider.readAudioActivity,
        resolveOwners: (@Sendable (AudioProcessActivitySnapshot) -> AudioProcessActivitySnapshot)? = nil,
        timeout: Duration = .milliseconds(250),
        reportDelay: @escaping @MainActor (String) -> Void = { DebugLogger.shared.warning($0, source: "MeetingAutoDetector") },
        timing: (@MainActor (String, Double) -> Void)? = nil
    ) {
        self.readOwners = readOwners
        self.readActivity = readActivity
        self.resolveOwners = resolveOwners
        self.timeout = timeout
        self.timing = timing
        self.reportDelay = reportDelay
    }

    func retryWhenAvailable(_ wake: (@MainActor () -> Void)?) {
        if self.inFlight { self.retry = wake } else { wake?() }
    }

    func snapshot() async -> AudioProcessActivitySnapshot {
        guard !Task.isCancelled else { return Self.unknown }
        guard !self.inFlight else {
            self.busyReads += 1
            self.timing?("total.busy", 0)
            return Self.unknown
        }
        self.inFlight = true
        self.busyReads = 0
        let request = Read(timeout: self.timeout, timing: self.timing)
        // A synchronous macOS query cannot be interrupted. Release only the caller
        // on expiry. Keep the single slot until the native work really drains.
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                request.waiter = continuation
                let timer = Task {
                    do { try await Task.sleep(until: request.deadline, clock: .continuous) } catch { return }
                    request.finish(Self.unknown)
                }
                Task {
                    let value = await self.read(request)
                    self.inFlight = false
                    let wake = self.retry
                    self.retry = nil
                    timer.cancel()
                    request.finish(value)
                    if let detail = request.delay, !request.cancelled.withLock({ $0 }),
                       self.lastDelayReport.map({ $0.duration(to: .now) >= .seconds(30) }) ?? true {
                        self.lastDelayReport = .now
                        self.reportDelay("audio-read-delayed " + detail + " busy=" + String(self.busyReads))
                    }
                    wake?()
                }
            }
        } onCancel: {
            request.cancelled.withLock { $0 = true }
            Task { @MainActor in request.finish(Self.unknown) }
        }
        guard !Task.isCancelled, ContinuousClock.now < request.deadline else { return Self.unknown }
        return result
    }

    private func read(_ request: Read) async -> AudioProcessActivitySnapshot {
        let readActivity = self.readActivity
        let resolveOwners = self.resolveOwners
        let sampledAt = UInt64(Date().timeIntervalSince1970 * 1_000_000)
        let live = self.readOwners == nil
        // Keep the upstream injected catalog contract. In production let HAL
        // narrow the candidate set before looking up LaunchServices metadata.
        let snapshot: AudioProcessActivitySnapshot
        if let readOwners = self.readOwners {
            guard let owners = await request.run("owners", work: readOwners),
                  let sample = await request.run("hal", onHAL: true, work: { readActivity(owners) })
            else { return Self.unknown }
            snapshot = sample
        } else {
            guard let sample = await request.run("hal", onHAL: true, work: { readActivity([]) }),
                  sample.queryState == .valid,
                  let verified = await request.run("owners", work: { Self.runningOwners(for: sample) })
            else { return Self.unknown }
            snapshot = verified
        }
        guard snapshot.queryState == .valid else { return snapshot }
        let resolved: AudioProcessActivitySnapshot? = await request.run("resolve") { () -> AudioProcessActivitySnapshot in
            if let resolveOwners { return resolveOwners(snapshot) }
            guard live else { return MeetingAudioProcessResolver.resolvingOwners(snapshot) }
            return MeetingAudioProcessResolver.resolvingOwners(
                snapshot,
                sampledAtMicros: sampledAt,
                identity: { pid, owner in Self.processIdentity(pid, owner) }
            )
        }
        return resolved ?? Self.unknown
    }

    @MainActor
    private final class Read {
        let start = ContinuousClock.now
        let deadline: ContinuousClock.Instant
        nonisolated let cancelled = OSAllocatedUnfairLock(initialState: false)
        var waiter: CheckedContinuation<AudioProcessActivitySnapshot, Never>?
        private let timing: (@MainActor (String, Double) -> Void)?
        private var stage = "owners"
        private(set) var delay: String?

        init(timeout: Duration, timing: (@MainActor (String, Double) -> Void)?) {
            self.deadline = self.start.advanced(by: timeout)
            self.timing = timing
        }

        func finish(_ result: AudioProcessActivitySnapshot) {
            guard let waiter = self.waiter else { return }
            self.waiter = nil
            let now = ContinuousClock.now
            let status: String
            if self.cancelled.withLock({ $0 }) {
                status = "cancelled"
            } else if now >= self.deadline {
                status = "timeout." + self.stage
            } else {
                status = result.queryState == .valid ? "valid" : "unknown"
            }
            self.timing?("total." + status, Self.milliseconds(self.start, now))
            waiter.resume(returning: result)
        }

        /// A deadline applies to the whole sample, including queue and main actor waits.
        /// An expired request cannot start a new stage, even if already enqueued.
        func run<T: Sendable>(_ name: String, onHAL: Bool = false, work: @escaping @Sendable () -> T) async -> T? {
            let queued = ContinuousClock.now
            guard self.waiter != nil, queued < self.deadline, !self.cancelled.withLock({ $0 }) else { return nil }
            self.stage = name
            let measure: @Sendable () -> (ContinuousClock.Instant, T?, ContinuousClock.Instant) = { [deadline, cancelled] in
                let started = ContinuousClock.now
                let value = started < deadline && !cancelled.withLock({ $0 }) ? work() : nil
                return (started, value, .now)
            }
            let sample: (ContinuousClock.Instant, T?, ContinuousClock.Instant)
            if onHAL {
                sample = await AudioTopologyListenerExecution.perform(measure)
            } else {
                sample = await withCheckedContinuation { continuation in
                    CoreAudioProcessActivityProvider.ownerQueue.async { continuation.resume(returning: measure()) }
                }
            }
            let resumed = ContinuousClock.now
            if resumed >= deadline {
                // Constant stage names and durations only. Never log applications, PIDs,
                // device names, call links or microphone state.
                let queue = Int(Self.milliseconds(queued, sample.0))
                let work = Int(Self.milliseconds(sample.0, sample.2))
                let resume = Int(Self.milliseconds(sample.2, resumed))
                self.delay = "stage=\(name) queue_ms=\(queue) work_ms=\(work) resume_ms=\(resume)"
            }
            self.timing?(name + ".queue", Self.milliseconds(queued, sample.0))
            self.timing?(name + ".work", Self.milliseconds(sample.0, sample.2))
            self.timing?(name + ".resume", Self.milliseconds(sample.2, resumed))
            return sample.1
        }

        private static func milliseconds(_ from: ContinuousClock.Instant, _ to: ContinuousClock.Instant) -> Double {
            let parts = from.duration(to: to).components
            return Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15
        }
    }

    // The mute monitor can discover an app before any audio stream is open.
    nonisolated static func runningOwners() -> [MeetingProcessOwner] {
        NSWorkspace.shared.runningApplications.compactMap(Self.owner)
    }

    private nonisolated static func owner(_ app: NSRunningApplication) -> MeetingProcessOwner? {
        let pid = app.processIdentifier
        guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier,
              let bundle = app.bundleIdentifier,
              app.activationPolicy == .regular || MeetingAppRegistry.tier(forBundleIdentifier: bundle) != nil,
              let path = app.bundleURL?.path, !app.isTerminated, app.processIdentifier == pid else { return nil }
        return MeetingProcessOwner(processID: pid, bundleIdentifier: bundle, bundlePath: path)
    }

    private nonisolated static func runningOwners(for sample: AudioProcessActivitySnapshot) -> AudioProcessActivitySnapshot {
        // An installed web app uses the parent browser's stream. Keep all such
        // browser instances even at silence so a release can be distinguished
        // from a missing or ambiguous parent.
        let parents = Set(MeetingAppRegistry.pwaBundlePrefixes.compactMap(MeetingAppRegistry.parentBrowser(ofWebApp:)))
        let browsers = parents.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
        var apps = [Int32: NSRunningApplication]()
        if sample.processes.contains(where: { $0.executablePath?.contains(".app/Contents/") == true }) {
            for app in NSWorkspace.shared.runningApplications { apps[app.processIdentifier] = app }
        }
        for browser in browsers { apps[browser.processIdentifier] = browser }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        apps[ownPID] = nil
        return self.selectOwners(
            sample,
            candidates: apps.keys,
            parents: Set(browsers.map(\.processIdentifier)),
            executable: self.executablePath(for:),
            metadata: { pid in apps[pid].flatMap(self.owner) }
        )
    }

    /// The kernel path is only a prefilter. The resolver still verifies canonical
    /// containment, helper ownership and duplicates. No identity survives this read.
    nonisolated static func selectOwners(
        _ sample: AudioProcessActivitySnapshot,
        candidates: some Sequence<Int32>,
        parents: Set<Int32>,
        executable: (Int32) -> String?,
        metadata: (Int32) -> MeetingProcessOwner?
    ) -> AudioProcessActivitySnapshot {
        let roots = Set(sample.processes.compactMap { process -> String? in
            guard let path = process.executablePath, let end = path.range(of: ".app/Contents/")?.upperBound else { return nil }
            return String(path[..<end])
        })
        var result = sample
        for pid in candidates where pid > 0 {
            guard let path = executable(pid) else { continue }
            guard parents.contains(pid) || roots.contains(where: { path.hasPrefix($0) }) else { continue }
            guard let owner = metadata(pid) else { continue }
            guard owner.processID == pid, executable(pid) == path else {
                return .init(processes: [], owners: [], queryState: .unknown)
            }
            result.owners.append(owner)
        }
        // If one of two parent apps disappears mid-sample, the surviving
        // browser must not acquire the other one's PWA by elimination.
        guard parents.isSubset(of: result.owners.map(\.processID)) else {
            return .init(processes: [], owners: [], queryState: .unknown)
        }
        // A slow lookup may outlive a helper or its PID. Never attribute the
        // previous sample's input to a replacement process.
        for process in sample.processes {
            guard let path = process.executablePath, executable(process.processID) == path else {
                return .init(processes: [], owners: [], queryState: .unknown)
            }
        }
        return result
    }

    /// AudioHardware.h defines zero as no I/O in either direction. A running
    /// process can still have neither stream active. Read both directional
    /// properties if aggregate state is true or unsupported.
    @available(macOS 14.4, *)
    nonisolated static func audioDirections(_ read: (AudioObjectPropertySelector) -> Bool?) -> (input: Bool, output: Bool)? {
        if read(kAudioProcessPropertyIsRunning) == false { return (false, false) }
        guard let input = read(kAudioProcessPropertyIsRunningInput),
              let output = read(kAudioProcessPropertyIsRunningOutput) else { return nil }
        return (input, output)
    }

    private nonisolated static func readAudioActivity(owners: [MeetingProcessOwner]) -> AudioProcessActivitySnapshot {
        guard #available(macOS 14.4, *) else {
            return AudioProcessActivitySnapshot(processes: [], owners: [], queryState: .unknown)
        }
        guard let processIDs = processObjectIDs() else {
            return AudioProcessActivitySnapshot(processes: [], owners: owners, queryState: .unknown)
        }
        var queryFailed = false
        let processes = processIDs.compactMap { processObjectID -> AudioProcessDescriptor? in
            guard let directions = Self.audioDirections({ Self.isRunning(processObjectID, selector: $0) })
            else { queryFailed = true; return nil }
            guard directions.input || directions.output else { return nil }
            guard let pid = Self.processID(for: processObjectID), pid > 0,
                  let path = Self.executablePath(for: pid),
                  Self.processID(for: processObjectID) == pid
            else { queryFailed = true; return nil }
            return AudioProcessDescriptor(
                processID: pid,
                bundleIdentifier: Self.bundleIdentifier(for: processObjectID),
                executablePath: path,
                isInputRunning: directions.input,
                isOutputRunning: directions.output
            )
        }
        // Missing executable identity is not equivalent to silence. Keep the whole sample
        // unknown so the detector preserves continuity without inventing an inactive edge.
        let state: AudioProcessActivitySnapshot.QueryState = queryFailed ? .unknown : .valid
        return AudioProcessActivitySnapshot(processes: processes, owners: owners, queryState: state)
    }

    private nonisolated static func processID(for objectID: AudioObjectID) -> Int32? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyPID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var pid: pid_t = 0
        var size = UInt32(MemoryLayout<pid_t>.size)
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &pid) == noErr else { return nil }
        return Int32(pid)
    }

    /// Only used off the main and HAL queues for duplicate browser roots.
    private nonisolated static func processIdentity(
        _ pid: Int32,
        _ expected: MeetingProcessOwner?
    ) -> MeetingAudioProcessResolver.ProcessIdentity? {
        var info = proc_bsdinfo()
        let size = MemoryLayout<proc_bsdinfo>.size
        guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(size)) == size,
              info.pbi_pid == UInt32(pid), let parent = Int32(exactly: info.pbi_ppid),
              let executable = self.executablePath(for: pid) else { return nil }
        if let expected {
            guard let app = NSRunningApplication(processIdentifier: pid),
                  app.processIdentifier == expected.processID, app.bundleIdentifier == expected.bundleIdentifier,
                  app.bundleURL?.path == expected.bundlePath, !app.isTerminated else { return nil }
        }
        return .init(
            pid: pid,
            parent: parent,
            startedMicros: info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec,
            executable: executable
        )
    }

    private nonisolated static func executablePath(for pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    // nil means unavailable; an empty result means available with no values.

    // swiftlint:disable:next discouraged_optional_collection
    nonisolated static func processObjectIDs() -> [AudioObjectID]? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        #if DEBUG
        AudioTopologyDiagnostics.record(
            .halQueryBegin,
            owner: .meetingDetector,
            objectID: systemObject,
            selector: address.mSelector,
            scope: address.mScope,
            element: address.mElement,
            queueRole: .dedicatedControl,
            phase: .listener
        )
        #endif
        let sizeStatus = AudioObjectGetPropertyDataSize(systemObject, &address, 0, nil, &size)
        #if DEBUG
        AudioTopologyDiagnostics.record(
            .halQueryEnd,
            owner: .meetingDetector,
            objectID: systemObject,
            selector: address.mSelector,
            scope: address.mScope,
            element: address.mElement,
            queueRole: .dedicatedControl,
            phase: .listener,
            status: sizeStatus
        )
        #endif
        guard sizeStatus == noErr, size % UInt32(MemoryLayout<AudioObjectID>.size) == 0 else { return nil }
        guard size > 0 else { return [] }
        var processIDs = Array(repeating: AudioObjectID(), count: Int(size) / MemoryLayout<AudioObjectID>.size)
        #if DEBUG
        AudioTopologyDiagnostics.record(
            .halQueryBegin,
            owner: .meetingDetector,
            objectID: systemObject,
            selector: address.mSelector,
            scope: address.mScope,
            element: address.mElement,
            queueRole: .dedicatedControl,
            phase: .listener
        )
        #endif
        let dataStatus = AudioObjectGetPropertyData(systemObject, &address, 0, nil, &size, &processIDs)
        #if DEBUG
        AudioTopologyDiagnostics.record(
            .halQueryEnd,
            owner: .meetingDetector,
            objectID: systemObject,
            selector: address.mSelector,
            scope: address.mScope,
            element: address.mElement,
            queueRole: .dedicatedControl,
            phase: .listener,
            status: dataStatus
        )
        #endif
        guard dataStatus == noErr, size % UInt32(MemoryLayout<AudioObjectID>.size) == 0 else { return nil }
        return Array(processIDs.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    nonisolated static func bundleIdentifier(for processID: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        #if DEBUG
        AudioTopologyDiagnostics.record(
            .halQueryBegin,
            owner: .meetingDetector,
            objectID: processID,
            selector: address.mSelector,
            scope: address.mScope,
            element: address.mElement,
            queueRole: .dedicatedControl,
            phase: .listener
        )
        #endif
        let status = AudioObjectGetPropertyData(processID, &address, 0, nil, &size, &value)
        #if DEBUG
        AudioTopologyDiagnostics.record(
            .halQueryEnd,
            owner: .meetingDetector,
            objectID: processID,
            selector: address.mSelector,
            scope: address.mScope,
            element: address.mElement,
            queueRole: .dedicatedControl,
            phase: .listener,
            status: status
        )
        #endif
        guard status == noErr else { return nil }
        return value as String
    }

    nonisolated static func isRunning(_ processID: AudioObjectID, selector: AudioObjectPropertySelector) -> Bool? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        #if DEBUG
        AudioTopologyDiagnostics.record(
            .halQueryBegin,
            owner: .meetingDetector,
            objectID: processID,
            selector: address.mSelector,
            scope: address.mScope,
            element: address.mElement,
            queueRole: .dedicatedControl,
            phase: .listener
        )
        #endif
        let status = AudioObjectGetPropertyData(processID, &address, 0, nil, &size, &value)
        #if DEBUG
        AudioTopologyDiagnostics.record(
            .halQueryEnd,
            owner: .meetingDetector,
            objectID: processID,
            selector: address.mSelector,
            scope: address.mScope,
            element: address.mElement,
            queueRole: .dedicatedControl,
            phase: .listener,
            status: status
        )
        #endif
        guard status == noErr, size == MemoryLayout<UInt32>.size else { return nil }
        return value != 0
    }
}

@MainActor
final class CGWindowSnapshotProvider: WindowSnapshotProviding {
    private let genericReader = MeetingGenericCallReader()

    func connectedWindow(processID: Int32, bundleIdentifier: String, browser: Bool, allowWeb: Bool) async -> MeetingGenericCallMatch? {
        await self.genericReader.connectedWindow(processID: processID, bundleIdentifier: bundleIdentifier, browser: browser, allowWeb: allowWeb)
    }
    private nonisolated static let axTimeout: Float = 0.25
    private nonisolated static let maxAXWindows = 8
    private let axQueue = DispatchQueue(label: "com.fluidvoice.meeting.autodetect.ax-title", qos: .utility)

    func snapshot(interestPIDs: Set<Int32>) async -> [WindowSnapshot] {
        let options: CGWindowListOption = [.optionAll, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return [] }
        var snapshots: [WindowSnapshot] = list.compactMap { info in
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? Int32,
                  interestPIDs.contains(ownerPID),
                  let windowNumber = info[kCGWindowNumber as String] as? UInt32,
                  let layer = info[kCGWindowLayer as String] as? Int
            else { return nil }
            let title = info[kCGWindowName as String] as? String
            return WindowSnapshot(
                processID: ownerPID,
                windowID: windowNumber,
                title: title,
                layer: layer,
                isOnScreen: info[kCGWindowIsOnscreen as String] as? Bool == true
            )
        }
        // The shared reader supplies explicit UI phases for registered modules. Legacy
        // title/audio evidence remains available if AX is temporarily unavailable.
        for pid in interestPIDs.sorted().prefix(16) {
            guard let app = NSRunningApplication(processIdentifier: pid), let bundle = app.bundleIdentifier,
                  !MeetingCommunicationModuleHost.snapshot.registry.candidates(bundleIdentifier: bundle).isEmpty else { continue }
            let application = MeetingApplicationIdentity(bundleIdentifier: bundle, processID: pid, displayName: app.localizedName ?? bundle)
            let observations: [MeetingCommunicationObservation] = await withCheckedContinuation { continuation in
                MeetingCommunicationAXProbe.shared.request(application: application, modules: MeetingCommunicationModuleHost.snapshot) {
                    continuation.resume(returning: $0 ?? [])
                }
            }
            guard !Task.isCancelled else { return [] }
            for observation in observations {
                if let index = snapshots.firstIndex(where: { $0.windowID == observation.snapshot.windowID && $0.processID == pid }) {
                    snapshots[index].communicationCallState = observation.evidence.callState
                }
            }
        }
        return snapshots
    }

    /// Zoom can expose a focused conference window but an empty AXWindows list
    /// on another desktop. Never substitute a settings dialog or another owner.
    nonisolated static func titleWindows<Element: Equatable>(
        _ listed: [Element],
        focused: () -> (window: Element, sameProcess: Bool, identifier: String?)?
    ) -> [Element] {
        MeetingCommunicationAXProbe.observationWindows(listed, allowFocused: true) {
            guard let match = focused(), match.sameProcess,
                  match.identifier == "zm.meeting.window.main" else { return nil }
            return match.window
        }
    }

    func titles(processID: Int32) async -> [String] {
        await withCheckedContinuation { continuation in
            self.axQueue.async {
                let app = AXUIElementCreateApplication(processID)
                _ = AXUIElementSetMessagingTimeout(app, Self.axTimeout)
                var value: CFTypeRef?
                guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
                      let listed = value as? [AXUIElement]
                else { continuation.resume(returning: []); return }
                let windows = Self.titleWindows(listed) {
                    guard NSRunningApplication(processIdentifier: processID)?.bundleIdentifier == "us.zoom.xos",
                          AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value) == .success,
                          let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
                    // swiftlint:disable:next force_cast - CF type verified above
                    let window = value as! AXUIElement
                    var pid: pid_t = 0
                    var identifier: CFTypeRef?
                    guard AXUIElementGetPid(window, &pid) == .success,
                          AXUIElementCopyAttributeValue(window, kAXIdentifierAttribute as CFString, &identifier) == .success
                    else { return nil }
                    return (window, pid == processID, identifier as? String)
                }
                var titles: [String] = []
                for window in windows.prefix(Self.maxAXWindows) {
                    var titleValue: CFTypeRef?
                    if AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &titleValue) == .success,
                       let title = titleValue as? String
                    {
                        titles.append(title)
                    }
                }
                continuation.resume(returning: titles)
            }
        }
    }
}

/// Dictation keeps its serial reader. Meeting discovery limits concurrency by
/// process and shares one deadline across the document and toolbar probes.
@MainActor
final class AXBrowserTabReader: BrowserTabReading {
    private nonisolated static let messagingTimeoutSeconds: Float = 0.3
    /// Safari nests its web area about six levels below the window (split group, tab group,
    /// groups, scroll area); Chrome and Edge sit shallower. Chrome-side subtrees are skipped by role.
    private nonisolated static let maxDepth = 9
    private nonisolated static let maxChildrenPerLevel = 24
    /// Upper bound on elements visited per read; keeps a sprawling window from stalling the poll loop.
    private nonisolated static let maxVisitedElements = 300
    private nonisolated static let skippedRoles: Set<String> = ["AXToolbar", "AXMenuBar", "AXMenu", "AXPopUpButton", "AXButton", "AXTextField", "AXStaticText", "AXImage"]
    private nonisolated static let circuitBreakerThreshold = 2

    /// Below the detector's 30 s confirm deadline minus a poll, so a breaker that trips while a
    /// call page loads still gets its single probe in time to confirm that call.
    nonisolated static let circuitBreakerCooldownSeconds: TimeInterval = 15

    private let queue: DispatchQueue
    private struct Browser: Hashable {
        let bundle: String
        let pid: Int32
    }
    private struct Failure {
        let count: Int
        let at: Date
        var delay: TimeInterval {
            guard count >= AXBrowserTabReader.circuitBreakerThreshold else { return 0 }
            let exponent = min(5, count - AXBrowserTabReader.circuitBreakerThreshold)
            return min(AXBrowserTabReader.circuitBreakerCooldownSeconds, 0.75 * Double(1 << exponent))
        }
    }
    private var failures: [Browser: Failure] = [:]
    private var probing = Set<Browser>()
    private var missingFocus: Browser?

    func focusUnavailable(bundleIdentifier: String, processID: Int32) -> Bool {
        self.missingFocus == Browser(bundle: bundleIdentifier, pid: processID)
    }
    private var lastLoggedRead: [String: String] = [:]
    private let now: () -> Date
    private let read: @Sendable (Int32) -> ReadOutcome
    private let log: (String) -> Void

    init(
        now: (() -> Date)? = nil,
        read: (@Sendable (Int32) -> ReadOutcome)? = nil,
        log: ((String) -> Void)? = nil,
        independentProcesses: Bool = false
    ) {
        self.queue = DispatchQueue(
            label: "com.fluidvoice.meeting.autodetect.ax",
            qos: independentProcesses ? .userInitiated : .utility,
            attributes: independentProcesses ? .concurrent : []
        )
        self.now = now ?? { Date() }
        self.read = read ?? { Self.readFrontmostTabURL(processID: $0) }
        self.log = log ?? { DebugLogger.shared.log($0, source: "MeetingAutoDetector") }
    }

    func frontmostTabURL(bundleIdentifier: String, processID: Int32) async -> BrowserTabURL? {
        guard !Task.isCancelled, processID > 0 else { return nil }
        let browser = Browser(bundle: bundleIdentifier, pid: processID)
        self.missingFocus = nil
        var isProbe = false
        if let failure = self.failures[browser], failure.delay > 0 {
            let elapsed = self.now().timeIntervalSince(failure.at)
            guard elapsed < 0 || elapsed >= failure.delay, self.probing.insert(browser).inserted else {
                self.logRead("browser-url-read outcome=tripped bundle=\(bundleIdentifier)", bundleIdentifier: bundleIdentifier)
                return nil
            }
            isProbe = true
        }
        defer { if isProbe { self.probing.remove(browser) } }

        let read = self.read
        let outcome = await withCheckedContinuation { (continuation: CheckedContinuation<ReadOutcome, Never>) in
            self.queue.async {
                continuation.resume(returning: read(processID))
            }
        }

        guard !Task.isCancelled else { return nil }
        switch outcome {
        case .missingFocusedWindow:
            self.missingFocus = browser
            self.failures[browser] = nil
            self.logRead("browser-url-read outcome=missing-focus bundle=\(bundleIdentifier)", bundleIdentifier: bundleIdentifier)
            return nil
        case let .found(url):
            self.failures[browser] = nil
            let inCall = MeetingInCallURLMatcher.isInCallURL(host: url.host, path: url.path)
            self.logRead("browser-url-read outcome=found host=\(inCall ? url.host : "other") in-call=\(inCall) bundle=\(bundleIdentifier)", bundleIdentifier: bundleIdentifier)
            return url
        case let .notFound(detail):
            self.failures[browser] = nil
            self.logRead("browser-url-read outcome=not-found detail=\(detail) trusted=\(AXIsProcessTrusted()) bundle=\(bundleIdentifier)", bundleIdentifier: bundleIdentifier)
            return nil
        case .timedOut:
            let count = (self.failures[browser]?.count ?? 0) + 1
            if count == 1, self.failures.count >= 32,
               let oldest = self.failures.min(by: { $0.value.at < $1.value.at })?.key {
                self.failures[oldest] = nil
            }
            self.failures[browser] = Failure(count: count, at: self.now())
            self.logRead("browser-url-read outcome=timed-out count=\(count) bundle=\(bundleIdentifier)", bundleIdentifier: bundleIdentifier)
            return nil
        }
    }

    /// A read repeats every poll; only a changed outcome is worth a log line.
    private func logRead(_ line: String, bundleIdentifier: String) {
        guard self.lastLoggedRead[bundleIdentifier] != line else { return }
        self.lastLoggedRead[bundleIdentifier] = line
        self.log(line)
    }

    nonisolated enum ReadOutcome {
        case found(BrowserTabURL)
        case missingFocusedWindow
        case notFound(String)
        case timedOut
    }

    /// Off-main: all work here is plain AX API calls bounded by the messaging timeout below.
    private nonisolated static func readFrontmostTabURL(processID: Int32) -> ReadOutcome {
        let appElement = AXUIElementCreateApplication(processID)
        _ = AXUIElementSetMessagingTimeout(appElement, Self.messagingTimeoutSeconds)

        var windowValue: CFTypeRef?
        let windowStatus = AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &windowValue)
        guard windowStatus != .cannotComplete else { return .timedOut }
        let windowElement: AXUIElement
        if windowStatus == .success, let window = MeetingWindowFocus.owned(windowValue, pid: processID) {
            windowElement = window
        } else if windowStatus == .noValue || windowStatus == .attributeUnsupported {
            var reader = MeetingMuteControlLocator.Reader()
            do {
                guard let window = try MeetingWindowFocus.recover(app: appElement, pid: processID, reader: &reader)
                else { return .missingFocusedWindow }
                windowElement = window
            } catch MeetingWindowFocus.FocusError.foreignElement {
                return .notFound("foreign-focus")
            } catch { return .timedOut }
        } else {
            return .notFound("focused-window status=\(windowStatus.rawValue)")
        }

        // The timeout of an app element does not cover each child of its
        // focused window. Reuse the bounded reader for the document walk.
        var reader = MeetingMuteControlLocator.Reader()
        let document: String?
        do { document = try reader.string(windowElement, "AXDocument") } catch { return .timedOut }
        let documentURL = document.flatMap(self.parse)
        if let url = documentURL, !MeetingBrowserCallEvidence.supports(url) {
            return .found(url)
        }

        var budget = Self.maxVisitedElements
        do {
            if let found = try self.findWebAreaURL(root: windowElement, depth: 0, budget: &budget, reader: &reader) {
                return .found(found)
            }
        } catch {
            // A read-only website lookup may still use the focused window's
            // own document, without any inferred call state.
            if let documentURL { return .found(documentURL) }
            return .timedOut
        }
        if let documentURL { return .found(documentURL) }
        return .notFound("document=\(document == nil ? "nil" : "set") webarea=miss")
    }

    /// Depth-first over container roles only; each level checks its own children for a web area first.
    private nonisolated static func findWebAreaURL(
        root: AXUIElement, depth: Int, budget: inout Int, reader: inout MeetingMuteControlLocator.Reader
    ) throws -> BrowserTabURL? {
        guard depth < self.maxDepth, budget > 0 else { return nil }
        guard let children = try reader.value(root, kAXChildrenAttribute as String) as? [AXUIElement] else { return nil }

        var containers: [AXUIElement] = []
        for child in children.prefix(Self.maxChildrenPerLevel) {
            budget -= 1
            guard budget > 0 else { return nil }
            let role = try reader.string(child, kAXRoleAttribute as String) ?? ""
            if role == "AXWebArea" {
                if let urlString = try reader.string(child, "AXURL"), var url = self.parse(urlString) {
                    url.callState = MeetingBrowserCallAXReader.state(webArea: child, url: url)
                    return url
                }
                continue
            }
            if !Self.skippedRoles.contains(role) { containers.append(child) }
        }
        for child in containers {
            if let found = try self.findWebAreaURL(root: child, depth: depth + 1, budget: &budget, reader: &reader) {
                return found
            }
            if budget <= 0 { return nil }
        }
        return nil
    }

    private nonisolated static func parse(_ urlString: String) -> BrowserTabURL? {
        guard let components = URLComponents(string: urlString), let host = components.host else { return nil }
        return BrowserTabURL(host: host, path: components.path)
    }
}

/// Reads recording/dictation/preview state without materializing the meeting coordinator (which
/// is a lazy getter — forcing it here would defeat the point of a standalone detector).
@MainActor
final class LiveDetectionActivityGate: DetectionActivityGate {
    var isIdle: Bool {
        if AppServices.shared.isMeetingSessionCoordinatorMaterialized {
            // Transcribing the previous call makes room for a recording of the next one.
            let coordinator = AppServices.shared.meetingSessionCoordinator
            if !coordinator.isQuiescent, coordinator.canStartNewRecording {
                return [nil, .meeting].contains(AppServices.shared.activeExclusiveActivityIfASRMaterialized)
            }
            guard !AppServices.shared.hasActiveMeetingSessionActivity else { return false }
        }
        return AppServices.shared.activeExclusiveActivityIfASRMaterialized == nil
    }

    func preflightPasses() -> Bool {
        if case .ready = self.preflightState() { return true }
        return false
    }

    func preflightState() -> DetectionPreflightState {
        guard self.isIdle else { return .busy }
        guard CGPreflightScreenCaptureAccess() else { return .needsSetup(.screenRecording) }
        guard AVCaptureDeviceAuthorization.isMicrophoneAuthorized() else { return .needsSetup(.microphone) }
        guard AppServices.shared.audioObserver.hasAvailableInputDevice else { return .needsSetup(.noInputDevice) }
        guard MeetingStorageReadiness.hasSufficientFreeSpace() else { return .needsSetup(.storage) }
        return .ready
    }
}

nonisolated enum AVCaptureDeviceAuthorization {
    static func isMicrophoneAuthorized() -> Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }
}

nonisolated enum MeetingStorageReadiness {
    static func hasSufficientFreeSpace() -> Bool {
        guard let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              let capacity = try? applicationSupport.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
              .volumeAvailableCapacityForImportantUsage
        else { return false }
        // Auto-detection can arm an online-call capture, so budget for the largest supported
        // topology until the user chooses an explicit in-room mode.
        return capacity >= MeetingPCMStoragePolicy.requiredFreeBytes(trackCount: 2)
    }
}
