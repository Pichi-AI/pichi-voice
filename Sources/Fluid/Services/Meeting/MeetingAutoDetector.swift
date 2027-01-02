import AppKit
import Foundation
import PichiCallObservation

/// Standalone meeting-detection state machine. Zero dependency on `MeetingSessionCoordinator` —
/// it reads activity state through `DetectionActivityGate` and never materializes the lazy
/// coordinator. Prompt-only: it never starts or stops a recording itself.
///
/// Every ambiguity resolves to no prompt: a false negative here is free, a false positive is not.
@MainActor
final class MeetingAutoDetector {
    /// Explicitly nonisolated: on macOS 15.4+ the synthesized main-actor deinit can abort until the OS runtime has the fix (swiftlang/swift#88036).
    nonisolated deinit {}

    // MARK: - Tunables (Phase A plan v2)

    static let coincidenceWindowSeconds: TimeInterval = 30
    static let confirmDeadlineSeconds: TimeInterval = 30
    static let frontmostLeadSeconds: TimeInterval = 15
    static let windowLossGraceSeconds: TimeInterval = 5
    static let micReleaseEpisodeEndSeconds: TimeInterval = 60
    /// How long the meeting app must have let go of its audio, or been gone, before we ask whether
    /// the meeting ended. Short blips (a device switch, a crash and relaunch) stay under it.
    static let endSignalGraceSeconds: TimeInterval = 20
    /// A positive post-call page does not need the reconnect grace used for ambiguous audio loss.
    static let browserPostCallGraceSeconds: TimeInterval = 2
    /// People still talking means the meeting is not over for them, whatever the app did. The
    /// question waits until nobody has said anything for this long.
    static let speechQuietSeconds: TimeInterval = 45
    static let dismissalSuppressionSeconds: TimeInterval = 30 * 60
    static let rollingDismissalWindowSeconds: TimeInterval = 14 * 24 * 3600
    static let dismissalCountThreshold = 3

    struct PromptRequest: Equatable {
        var episodeID: UUID
        var bundleIdentifier: String
        var pid: Int32
        var tier: MeetingDetectionTier
        var cta: PromptCTA = .record
        /// Browser tier only: the meeting service behind the tab, e.g. "Google Meet".
        var serviceName: String? = nil
        var communicationModuleID: String? = nil
        var browserCallEvidence: String? = nil
    }

    static func serviceName(forEvidenceKey key: String) -> String? {
        guard key.hasPrefix("url:") else { return nil }
        let host = key.dropFirst(4).split(separator: "/").first.map(String.init)?.lowercased() ?? ""
        if host == "meet.google.com" { return "Google Meet" }
        if host.hasSuffix("zoom.us") { return "Zoom" }
        if host.hasPrefix("teams.") { return "Microsoft Teams" }
        if host.contains("whereby.com") { return "Whereby" }
        if host == "meet.jit.si" { return "Jitsi" }
        let address = key.dropFirst(4)
        let path = address.firstIndex(of: "/").map { String(address[$0...]) } ?? ""
        return MeetingCommunicationModuleHost.serviceName(host: host, path: path)
    }

    enum PromptCTA: String, Equatable { case record, setup }

    enum Health: String, Equatable {
        case ready
        case zoomWindowTitleUnreadable
    }

    struct ResolvedTarget: Equatable {
        var bundleIdentifier: String
        var pid: Int32
        /// Set only for Tier 1 native evidence — the window auto-detection actually found.
        var windowID: UInt32?
    }

    var onPromptRequested: ((PromptRequest) -> Void)?
    var onStillRecordingNudge: (() -> Void)?
    /// End evidence was withdrawn or its recording ended. Cancel the prompt and pending stop.
    var onStillRecordingNudgeWithdrawn: (() -> Void)?
    var onSuggestDisablingAutoDetect: (() -> Void)?
    var onEpisodeInvalidated: ((UUID) -> Void)?
    var onRecordingCommunicationModuleIdentified: ((MeetingSessionID, String) -> Void)?
    var onHealthChanged: ((Health) -> Void)?
    /// Independent of prompt presentation/consumption; selecting a source never starts capture.
    var onAutomaticTargetChanged: ((ResolvedTarget?) -> Void)?
    /// After a re-arm. The disarm dropped the end watch of a recording that may still be running.
    var onRearmed: (() -> Void)?
    /// Wakes the existing scheduler without waiting for its next maintenance tick.
    var onDetectionWakeup: (() -> Void)?
    /// The login session's state, read before a re-arm. Replaced by tests.
    var sessionInfo: () -> [String: Any] = { CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:] }
    private(set) var automaticTarget: ResolvedTarget?

    private struct CandidateRecord {
        var incarnation: UInt64
        var pid: Int32
        var bundleIdentifier: String
        var tier: MeetingDetectionTier
        var lastFrontmostAt: Date?
        var audioEvidenceAt: Date?
        var audioEvidenceSource: AudioEvidenceSource?
        var processAudioWasActive = false
        var processAudioObserved = false
        var processAudioInactiveAt: Date?
        var windowEvidenceAt: Date?
        var windowEvidenceKey: String?
        var windowEvidenceWindowID: UInt32?
        var hasLiveWindow = false
        var windowLostAt: Date?
        var communicationCallState: CommunicationCallState?
        var communicationModuleID: String?
        /// The windows or tab the explicit phase was read from. The phase lapses with them.
        var communicationCallStateSources: Set<String> = []
        /// Last time a browser tab showed the explicit phase.
        var communicationCallStateReadAt: Date?
        var explicitCallEndedAt: Date?
        var unregistered = false
        var genericMatch: MeetingGenericCallMatch?
        var verifiedBrowserWindowID: UInt32?
        var pageRoom: MeetingBrowserSignal.Room?
        // An AX timeout can retire the window key before the page goes away.
        // Keep only the conflicting page's opaque visit ID, never its address.
        var conflictedPage: UUID?
        var previewSource: Preview?
        var joinedFromPreview = false
    }

    private struct Preview {
        let module: String
        let host: String
        let path: String
        var awaitingToolbar = false

        func matches(_ tab: BrowserTabURL) -> Bool {
            host == tab.host && path == tab.path && (tab.communicationModuleID == nil || module == tab.communicationModuleID)
        }
    }

    private enum AudioEvidenceSource: Equatable {
        case device
        case process
    }

    private struct Episode {
        var id: UUID
        var pid: Int32
        var bundleIdentifier: String
        var tier: MeetingDetectionTier
        var key: String
        var windowID: UInt32?
        var confirmedAt: Date
        var browserWindowID: UInt32?
        var setupOnly = false
        var consumed = false
        var duplicateEpisodeRejectionLogged = false
    }

    /// The meeting app behind our own live recording. Kept apart from the episode, which is
    /// retired by rules written for the next start prompt and can go while we still record.
    private struct WatchedRecording {
        var sessionID: MeetingSessionID? = nil
        var pid: Int32
        var bundleIdentifier: String
        var tier: MeetingDetectionTier
        var incarnation: UInt64?
        /// The app's own audio was seen running during this recording, so seeing it stop means something.
        var sawProcessAudio = false
        var appGoneAt: Date?
        /// Browser meetings only: when the browser was first seen without the microphone.
        var browserMicReleasedAt: Date?
        /// Keep a confirmed resume until the connected browser tab can be identified.
        var browserMicResumedAfterRelease = false
        var browserMicUnknown = false
        var browserCallEvidenceKey: String?
        /// Chrome can release its input on mute. The watch outlives the discovery
        /// episode and a page heartbeat, including when both are silent for minutes.
        var needsBrowserEndProof = false
        var watchedPage: MeetingBrowserSignal.Room?
        var browserCallEndedAt: Date?
        var asked = false
        /// The user waved the question away. It stays away for the rest of this recording.
        var silenced = false
    }

    private let workspaceEvents: any WorkspaceEventsProviding
    private let micActivity: any MicActivitySignalProviding
    private let audioProcessActivity: any AudioProcessActivityProviding
    private let windowSnapshotProvider: any WindowSnapshotProviding
    private let browserTabReader: any BrowserTabReading
    private var pageObservation: (id: UUID, source: any MeetingBrowserSignalListening)?
    private var pageSignals: (any MeetingBrowserSignalListening)? { self.pageObservation?.source }
    private let activityGate: any DetectionActivityGate
    private let clock: any MeetingClockProviding
    private let isNativeDetectionEnabled: () -> Bool
    private let isBrowserDetectionEnabled: () -> Bool
    private let lastSpeechAt: () -> Date?
    private let rejectionLogger: (String) -> Void
    private var lastLoggedRejectionByPID: [Int32: String] = [:]

    private var records: [Int32: CandidateRecord] = [:] {
        didSet { self.publishAutomaticTarget() }
    }

    private var lastMicReleaseAt: Date?
    private var episodesByKey: [String: Episode] = [:] {
        didSet { self.publishAutomaticTarget() }
    }

    private var activeConsumedEpisodeKey: String?
    private var watchedRecording: WatchedRecording?
    private struct AwaitingCall {
        let sessionID: MeetingSessionID
        let bundleIdentifier: String?
        var restriction: MeetingBrowserEndRestriction?
    }

    private var recordingAwaitingCall: AwaitingCall?
    private var dismissedBundleUntil: [String: Date] = [:]
    private var dismissalTimestamps: [Date] = []
    private var pollTask: Task<Void, Never>?
    private var externallyDriven = false
    private var runGeneration: UInt64 = 0
    private var candidateIncarnation: UInt64 = 0
    private var lastBrowserPollAt: [Int32: Date] = [:]
    private var titleEnrichmentGeneration: [Int32: UInt64] = [:]
    private var titleEnrichmentInFlight: Set<Int32> = []
    private var lastHealth: Health?
    private var audioQueryUnknown = false
    private var recoveryRevision: UInt64?
    private var lastEndWatchStatus: String?
    private var processObservationID: UUID?
    private var inputListening: Bool { self.processObservationID != nil }
    private var microphoneObservationID: UUID?
    private var disarmed = false
    private var inputRevision: UInt64 = 0
    private var sampledRevision: UInt64 = 0
    private var committedRevision: UInt64?
    private var ambiguousOwners: Set<Int32> = []
    private var retryInput: Task<Void, Never>?
    private var standaloneWakeup: Task<Void, Never>?
    private var inputDirty = false
    private var hasInputOwner = false
    private var scanning = false
    private var pendingConfirmations: [Int32: UInt64]?
    private var pendingJoinPID: Int32?
    private var retryJoin: Task<Void, Never>?
    private var lastJoinWakeup: Date?
    /// When each app was last in front before a disarm cleared the records.
    private var frontmostBeforeDisarm: [Int32: (bundleIdentifier: String, at: Date)] = [:]

    init(
        workspaceEvents: any WorkspaceEventsProviding,
        micActivity: any MicActivitySignalProviding,
        audioProcessActivity: any AudioProcessActivityProviding,
        windowSnapshotProvider: any WindowSnapshotProviding,
        browserTabReader: any BrowserTabReading,
        activityGate: any DetectionActivityGate,
        clock: any MeetingClockProviding,
        isNativeDetectionEnabled: @escaping () -> Bool,
        isBrowserDetectionEnabled: @escaping () -> Bool,
        lastSpeechAt: @escaping () -> Date? = { nil },
        rejectionLogger: @escaping (String) -> Void = { DebugLogger.shared.log($0, source: "MeetingAutoDetector") }
    ) {
        self.workspaceEvents = workspaceEvents
        self.micActivity = micActivity
        self.audioProcessActivity = audioProcessActivity
        self.windowSnapshotProvider = windowSnapshotProvider
        self.browserTabReader = browserTabReader
        self.activityGate = activityGate
        self.clock = clock
        self.isNativeDetectionEnabled = isNativeDetectionEnabled
        self.isBrowserDetectionEnabled = isBrowserDetectionEnabled
        self.lastSpeechAt = lastSpeechAt
        self.rejectionLogger = rejectionLogger
    }

    // MARK: - Lifecycle

    func start(externallyDriven: Bool = false) {
        guard self.pollTask == nil, !self.externallyDriven else { return }
        self.externallyDriven = externallyDriven
        self.runGeneration &+= 1
        let runGeneration = self.runGeneration
        self.workspaceEvents.onEvent = { [weak self] event in
            guard let self, !self.disarmed, self.runGeneration == runGeneration else { return }
            self.handleWorkspaceEvent(event, at: self.clock.now())
        }
        self.workspaceEvents.start(isRegistryApp: { MeetingAppRegistry.tier(forBundleIdentifier: $0) != nil }) { [weak self] backfill in
            self?.handleBackfill(backfill)
        }
        self.disarmed = false
        self.reconcileInputListener()
        self.installTransientDisarmObservers()

        guard !externallyDriven else { return }
        self.pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard let self else { return }
                await self.pollTick(runGeneration: runGeneration)
            }
        }
    }

    func stop() {
        self.stopInputListener()
        self.recordingStopped(reason: "detector-stopped")
        self.automaticTarget = nil
        self.onAutomaticTargetChanged?(nil)
        self.runGeneration &+= 1
        self.pollTask?.cancel()
        self.pollTask = nil
        self.externallyDriven = false
        self.workspaceEvents.stop()
        self.titleEnrichmentInFlight.removeAll()
        self.titleEnrichmentGeneration.removeAll()
        self.removeTransientDisarmObservers()
        self.lastLoggedRejectionByPID.removeAll()
        self.frontmostBeforeDisarm = [:]
        self.lastMicReleaseAt = nil
        self.records = [:]
        self.episodesByKey = [:]
        self.lastBrowserPollAt = [:]
        self.activeConsumedEpisodeKey = nil
    }

    /// The device listener belongs to this detector, including on systems without
    /// per-process events. Stopping it must also invalidate callbacks already queued.
    private func startMicrophoneObservation() {
        guard self.microphoneObservationID == nil else { return }
        let id = UUID()
        self.microphoneObservationID = id
        self.micActivity.onEdge = { [weak self] edge in
            guard let self, self.microphoneObservationID == id, !self.disarmed else { return }
            if self.inputListening {
                // The device may already be busy, or have been opened by dictation.
                // Never credit every recently foreground app with this microphone.
                self.inputChanged()
            } else if self.audioProcessActivity.inputEvents == nil {
                self.handleMicEdge(edge, at: self.clock.now())
            }
        }
        self.micActivity.start()
    }

    private func stopMicrophoneObservation() {
        guard self.microphoneObservationID != nil else { return }
        self.microphoneObservationID = nil
        self.micActivity.onEdge = nil
        self.micActivity.stop()
        // Keep an observed release until its episode expires, even with detection off.
        // Teams and Webex can retain the same window across successive calls.
        self.clearDeviceAudioEvidence()
    }

    private func reconcileInputListener() {
        let enabled = !self.disarmed && (self.isNativeDetectionEnabled() || self.isBrowserDetectionEnabled()
            || self.watchedRecording != nil || self.recordingAwaitingCall != nil)
        guard enabled else {
            if self.microphoneObservationID != nil || self.inputListening || self.pageSignals != nil {
                self.stopInputListener()
            }
            return
        }
        // Establish owner attribution before the first device callback, even if start is synchronous.
        defer { self.startMicrophoneObservation() }
        guard let events = self.audioProcessActivity.inputEvents else { return }
        if self.isBrowserDetectionEnabled() {
            if self.pageSignals == nil, let source = self.browserTabReader.signalSource {
                let id = UUID()
                self.pageObservation = (id, source)
                source.start { [weak self] in
                    guard let self, self.pageObservation?.id == id, self.inputListening,
                          !self.disarmed, self.isBrowserDetectionEnabled() else { return }
                    self.inputRevision &+= 1
                    self.restrictPendingEndWatch()
                    // The menu uses the published target before the async poll
                    // can finish. Withdraw it immediately on new page evidence.
                    if self.automaticTarget?.bundleIdentifier == "com.google.Chrome" {
                        self.publishAutomaticTarget()
                    }
                    self.wakeForInput()
                }
                // A manual recording can start the shared page transport before
                // the detector is materialized. No new page event is guaranteed.
                self.restrictPendingEndWatch()
            }
        } else {
            self.stopPageObservation()
        }
        guard !self.inputListening else { return }
        let id = UUID()
        self.processObservationID = id
        events.start { [weak self] in
            guard let self, self.processObservationID == id else { return }
            self.inputChanged()
        }
    }

    private func stopPageObservation() {
        let source = self.pageSignals
        self.pageObservation = nil
        source?.stop()
    }

    private func stopInputListener() {
        let wasListening = self.inputListening
        self.processObservationID = nil
        self.stopMicrophoneObservation()
        self.cancelAudioRecovery()
        self.stopPageObservation()
        self.observePendingJoin(nil)
        if wasListening { self.audioProcessActivity.inputEvents?.stop() }
        self.retryInput?.cancel()
        self.retryInput = nil
        self.standaloneWakeup?.cancel()
        self.standaloneWakeup = nil
        self.inputDirty = false
        self.hasInputOwner = false
        self.committedRevision = nil
        self.ambiguousOwners.removeAll()
        self.inputRevision &+= 1
    }

    private func inputChanged() {
        guard self.inputListening, !self.disarmed else { return }
        self.inputRevision &+= 1
        self.wakeForInput()
        // HAL can notify before the stream starts and before a toolbar is mounted.
        // Bound the retry burst. There is no additional recurring timer.
        self.retryInput?.cancel()
        self.retryInput = Task { [weak self] in
            for delay in [140, 420] {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard let self, self.inputListening, !Task.isCancelled else { return }
                self.wakeForInput()
            }
        }
    }

    /// One retry per input change or failure episode. The ordinary two-second
    /// tick remains the backstop for persistent failures. A wakeup is never proof.
    private func requestAudioRecovery() {
        let revision = self.inputRevision
        guard self.inputListening, self.recoveryRevision != revision else { return }
        self.recoveryRevision = revision
        let generation = self.runGeneration
        self.audioProcessActivity.retryWhenAvailable { [weak self] in
            guard let self, self.inputListening, !self.disarmed, self.audioQueryUnknown,
                  self.runGeneration == generation, self.inputRevision == revision,
                  self.recoveryRevision == revision else { return }
            self.wakeForInput()
        }
    }

    private func cancelAudioRecovery() {
        guard self.recoveryRevision != nil else { return }
        self.recoveryRevision = nil
        self.audioProcessActivity.retryWhenAvailable(nil)
    }

    private func wakeForInput() {
        self.inputDirty = true
        if let onDetectionWakeup { onDetectionWakeup(); return }
        guard self.standaloneWakeup == nil, !self.scanning else { return }
        self.standaloneWakeup = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            self.standaloneWakeup = nil
            await self.pollTick()
        }
    }

    /// A preview can already own the same audio stream. Treat a change of focus
    /// as a wakeup only. No focused element or value is used to infer a call.
    private func observePendingJoin(_ pid: Int32?) {
        guard self.pendingJoinPID != pid else { return }
        self.retryJoin?.cancel()
        self.retryJoin = nil
        self.pendingJoinPID = pid
        self.lastJoinWakeup = nil
        self.workspaceEvents.observePendingJoin(processID: pid) { [weak self] in
            guard let self, let pid, self.pendingJoinPID == pid, self.inputListening,
                  let record = self.records[pid],
                  self.workspaceEvents.frontmostProcessID == pid || record.previewSource != nil,
                  self.shouldObserve(record), record.processAudioWasActive, !record.hasLiveWindow else { return }
            let now = self.clock.now()
            guard self.lastJoinWakeup.map({ now.timeIntervalSince($0) >= 0.25 }) ?? true else { return }
            self.lastJoinWakeup = now
            // UI activity in an unrelated preview does not invalidate a
            // confirmed call's audio or interfere with its pending Start.
            self.wakeForInput()
            if record.tier == .browserTier2 { self.scheduleJoinChecks(pid) }
        }
    }

    /// The last prejoin control can disappear just before the Leave button
    /// mounts without any change of audio ownership or application focus.
    private func scheduleJoinChecks(_ pid: Int32) {
        guard self.retryJoin == nil, self.pendingJoinPID == pid else { return }
        self.retryJoin = Task { [weak self] in
            for (attempt, delay) in [180, 230, 340, 590].enumerated() {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard let self, !Task.isCancelled, self.pendingJoinPID == pid else { return }
                guard let record = self.records[pid], !record.hasLiveWindow,
                      record.processAudioWasActive, self.shouldObserve(record) else { break }
                // A browser can expose no preview controls at all during a
                // route change. Give only the focused owner two short retries.
                if record.previewSource == nil, attempt >= 2 || self.workspaceEvents.frontmostProcessID != pid { break }
                self.wakeForInput()
            }
            self?.retryJoin = nil
        }
    }

    private func pendingOwner() -> Int32? {
        guard self.inputListening, self.hasInputOwner, !self.audioQueryUnknown,
              self.activityGate.isIdle || self.recordingAwaitingCall != nil else { return nil }
        let front = self.workspaceEvents.frontmostProcessID
        var preview: Int32?
        var count = 0
        for (pid, record) in self.records where record.processAudioWasActive && !record.hasLiveWindow {
            guard !self.ambiguousOwners.contains(pid), self.shouldObserve(record) else { continue }
            if front == pid { return pid }
            if record.previewSource != nil { preview = pid; count += 1 }
        }
        return count == 1 ? preview : nil
    }

    func pollTick(runGeneration: UInt64? = nil) async {
        let runGeneration = runGeneration ?? self.runGeneration
        guard !self.scanning, !self.disarmed, self.isCurrentRun(runGeneration) else { return }
        self.scanning = true
        defer {
            self.pendingConfirmations = nil
            self.scanning = false
            if self.inputDirty, self.onDetectionWakeup == nil { self.wakeForInput() }
        }
        self.reconcileInputListener()
        if self.inputListening { self.pendingConfirmations = [:] }
        let immediate = self.inputDirty
        self.inputDirty = false
        let revision = self.inputRevision
        self.sampledRevision = revision
        let now = self.clock.now()
        if immediate || self.shouldPollAudio {
            await self.pollAudioProcessActivity(at: now, expectedRunGeneration: runGeneration, immediate: immediate)
            guard self.isCurrentRun(runGeneration), self.inputRevision == revision else { return }
        }
        if self.shouldCollectEvidence(at: now) {
            if self.isNativeDetectionEnabled() || self.watchedRecording?.tier == .nativeTier1 {
                let nativePIDs = Set(self.records.filter {
                    $0.value.tier == .nativeTier1 && !$0.value.unregistered && self.needsWindow($0.value)
                }.keys)
                if !nativePIDs.isEmpty {
                    let incarnations = self.records.filter { nativePIDs.contains($0.key) }.mapValues(\.incarnation)
                    let snapshots = await self.nativeWindows(nativePIDs)
                    guard self.isCurrentRun(runGeneration), self.inputRevision == revision else { return }
                    let current = nativePIDs.filter { self.records[$0]?.incarnation == incarnations[$0] }
                    self.handleWindowSnapshot(snapshots, at: now, limitedTo: current)
                }
            }
            if self.isBrowserDetectionEnabled() || self.watchedRecording?.tier == .browserTier2 {
                await self.pollBrowserTabsIfDue(at: now, runGeneration: runGeneration, immediate: immediate)
                guard self.isCurrentRun(runGeneration), self.inputRevision == revision else { return }
            }
            if self.inputListening, let pid = self.workspaceEvents.frontmostProcessID,
               let record = self.records[pid], record.unregistered,
               record.processAudioWasActive || self.watchedRecording?.pid == pid {
                await self.verifyGeneric(record, runGeneration: runGeneration)
            }
        } else {
            // Unwatched, a Teams or Webex window can close unseen. Forget it so the next mic edge
            // waits for a fresh snapshot instead of confirming on a window that may be gone.
            for (pid, record) in self.records where record.hasLiveWindow && !Self.liveWindowIsCallEvidence(record) {
                self.records[pid]?.hasLiveWindow = false
                self.records[pid]?.windowEvidenceAt = nil
                self.records[pid]?.windowEvidenceKey = nil
                self.records[pid]?.windowEvidenceWindowID = nil
            }
        }
        guard self.isCurrentRun(runGeneration), self.inputRevision == revision else { return }
        self.committedRevision = revision
        self.observePendingJoin(self.pendingOwner())
        // Publish only after the complete snapshot is current. The prompt can be
        // tapped synchronously and must never escape from an interrupted scan.
        if let pending = self.pendingConfirmations {
            self.pendingConfirmations = nil
            for (pid, incarnation) in pending where self.records[pid]?.incarnation == incarnation {
                self.attemptConfirm(pid: pid, at: self.clock.now())
            }
        }
        guard self.isCurrentRun(runGeneration), self.inputRevision == revision else { return }
        self.tick(at: self.clock.now())
    }

    private func isCurrentRun(_ generation: UInt64) -> Bool {
        !Task.isCancelled && !self.disarmed && self.runGeneration == generation && (self.pollTask != nil || self.externallyDriven)
    }

    private var shouldPollAudio: Bool {
        // A snapshot costs dozens of CoreAudio and LaunchServices calls. With no native meeting
        // app running and nothing being watched, nothing reads it, so skip it while idle.
        (self.inputListening ? self.hasInputOwner || self.audioQueryUnknown :
            self.isNativeDetectionEnabled() && self.records.values.contains { $0.tier == .nativeTier1 })
            || self.watchedRecording != nil
            || (self.recordingAwaitingCall != nil && self.isBrowserDetectionEnabled())
    }

    private func shouldObserve(_ record: CandidateRecord) -> Bool {
        if record.tier == .nativeTier1 ? self.isNativeDetectionEnabled() : self.isBrowserDetectionEnabled() { return true }
        guard let watched = self.watchedRecording else { return false }
        return watched.pid == record.pid && watched.bundleIdentifier == record.bundleIdentifier && watched.incarnation == record.incarnation
    }

    private func needsWindow(_ record: CandidateRecord) -> Bool {
        self.shouldObserve(record) && (!self.inputListening || record.processAudioWasActive
            || self.watchedRecording?.pid == record.pid || self.episodesByKey.values.contains { $0.pid == record.pid })
    }

    /// Zoom's meeting-titled window and an in-call tab mean a call. Teams and Webex count any
    /// window as live (see `matchingNativeWindow`) and keep one open all day.
    private static func liveWindowIsCallEvidence(_ record: CandidateRecord) -> Bool {
        record.tier == .browserTier2 || record.bundleIdentifier == "us.zoom.xos"
    }

    private func shouldCollectEvidence(at now: Date) -> Bool {
        if self.watchedRecording != nil || self.recordingAwaitingCall != nil { return true }
        if !self.episodesByKey.isEmpty { return true }
        return self.records.values.contains { record in
            // windowLostAt is never cleared, so an old loss would keep window and tab reads
            // running until the app quits. Past the episode-end window it says nothing new.
            (record.hasLiveWindow && Self.liveWindowIsCallEvidence(record))
                || record.windowLostAt.map { now.timeIntervalSince($0) <= Self.micReleaseEpisodeEndSeconds } == true
                || record.audioEvidenceAt.map { now.timeIntervalSince($0) <= Self.confirmDeadlineSeconds } == true
        }
    }

    /// Match the real owner, not the front tab. An observation cannot supply a
    /// capture window, a microphone command, a name or a calendar URL.
    func browserObservation(for pid: Int32) -> MeetingBrowserSignal? {
        guard self.isBrowserDetectionEnabled(), self.inputListening, !self.disarmed,
              let record = self.records[pid], record.bundleIdentifier == "com.google.Chrome",
              record.hasLiveWindow, case let .connected(signal) = self.pageSignals?.evidence(for: pid),
              record.windowEvidenceKey == signal.key, record.communicationModuleID == signal.provider else { return nil }
        return signal
    }

    private func pageEvidenceIsCurrent(_ record: CandidateRecord) -> Bool {
        if record.windowEvidenceKey?.hasPrefix("page:") == true {
            return self.browserObservation(for: record.pid) != nil
        }
        guard record.bundleIdentifier == "com.google.Chrome", let source = self.pageSignals else { return true }
        switch source.evidence(for: record.pid) {
        case .absent:
            self.records[record.pid]?.conflictedPage = nil
            return true
        case .ambiguous: return false
        case let .connected(signal):
            // A known conflict suppresses the offer. An unknown room can still offer setup.
            let match = self.matchesRoom(signal.room, record: record)
            if match == true { self.records[record.pid]?.conflictedPage = nil }
            if match == false { self.records[record.pid]?.conflictedPage = signal.session }
            return self.records[record.pid]?.conflictedPage != signal.session
        }
    }

    private func matchesRoom(_ room: MeetingBrowserSignal.Room, record: CandidateRecord) -> Bool? {
        guard let key = record.windowEvidenceKey, key.hasPrefix("url:") else { return nil }
        if let module = record.communicationModuleID, module != room.provider { return false }
        return self.pageSignals?.matchesRoom(room, document: "https://" + String(key.dropFirst(4)))
    }

    /// A browser process may own several documents. Never infer a safe microphone
    /// or a target window from a page message. A contrary hint can veto a shortcut.
    private func requiresExplicitSetup(_ record: CandidateRecord) -> Bool {
        if record.windowEvidenceKey?.hasPrefix("page:") == true { return true }
        guard record.bundleIdentifier == "com.google.Chrome", let source = self.pageSignals else { return false }
        switch source.evidence(for: record.pid) {
        case .absent: return false
        case .ambiguous: return true
        case let .connected(signal):
            guard signal.provider == record.communicationModuleID, signal.mute == .unmuted,
                  record.verifiedBrowserWindowID != nil else { return true }
            // Only v1 lacks a room tag. A v2 shortcut requires a positive match to the AX document.
            return signal.version != 1 && self.matchesRoom(signal.room, record: record) != true
        }
    }

    private func observePage(_ record: CandidateRecord, at now: Date) -> Bool {
        guard record.bundleIdentifier == "com.google.Chrome", self.inputListening else { return false }
        let pid = record.pid
        let bound = record.windowEvidenceKey?.hasPrefix("page:") == true
        let source = self.isBrowserDetectionEnabled() ? self.pageSignals : nil
        let evidence = source?.evidence(for: pid) ?? .absent
        if evidence == .absent { self.records[pid]?.conflictedPage = nil }
        let replacement: Bool
        if case let .connected(next) = evidence { replacement = next.key != record.windowEvidenceKey }
        else { replacement = false }
        let ended = record.pageRoom.map { source?.ended($0, pid: pid) == true } ?? false
        if bound, let key = record.windowEvidenceKey, replacement || ended {
            // Retire the offer. The recording checks its own page identity independently.
            let episodeKey = "pid:\(pid)|\(key)"
            if let episode = self.episodesByKey.removeValue(forKey: episodeKey), !episode.consumed {
                self.onEpisodeInvalidated?(episode.id)
            }
            self.handleBrowserTabURL(nil, pid: pid, bundleIdentifier: record.bundleIdentifier, at: now)
            self.records[pid]?.windowEvidenceKey = nil
            self.records[pid]?.pageRoom = nil
            self.records[pid]?.windowEvidenceAt = nil
            self.records[pid]?.communicationCallState = ended ? .ended : nil
            self.records[pid]?.communicationModuleID = nil
            if replacement { self.wakeForInput() }
            return true
        }
        if evidence == .ambiguous {
            self.handleBrowserTabURL(nil, pid: pid, bundleIdentifier: record.bundleIdentifier, at: now)
            return true
        }
        guard case let .connected(signal) = evidence,
              MeetingCommunicationModuleHost.snapshot.registration(id: signal.provider) != nil else {
            if bound, self.records[pid]?.hasLiveWindow == true {
                self.handleBrowserTabURL(nil, pid: pid, bundleIdentifier: record.bundleIdentifier, at: now)
            }
            // The old key suppresses duplicate prompts, but has no authority
            // to prevent an independent read of the current browser window.
            return false
        }
        // An existing AX episode is already tied to a document. Never rebind
        // it to a page on the strength of the browser PID alone.
        if !bound && self.episodesByKey.values.contains(where: { $0.pid == pid }) { return false }
        if !bound, record.conflictedPage == signal.session || self.matchesRoom(signal.room, record: record) == false {
            self.records[pid]?.conflictedPage = signal.session
            self.handleBrowserTabURL(nil, pid: pid, bundleIdentifier: record.bundleIdentifier, at: now)
            return true
        }
        if bound {
            self.noteBrowserCallState(.inCall, key: signal.key, pid: pid, bundleIdentifier: record.bundleIdentifier, at: now)
        }
        guard record.processAudioWasActive, !self.audioQueryUnknown, !self.ambiguousOwners.contains(pid) else { return true }
        var current = record
        current.genericMatch = nil
        current.verifiedBrowserWindowID = nil
        current.windowEvidenceWindowID = nil
        current.windowEvidenceAt = now
        current.windowEvidenceKey = signal.key
        current.pageRoom = signal.room
        current.conflictedPage = nil
        current.hasLiveWindow = true
        current.windowLostAt = nil
        current.previewSource = nil
        current.joinedFromPreview = false
        current.communicationCallState = .inCall
        current.communicationModuleID = signal.provider
        current.communicationCallStateSources = [signal.key]
        current.communicationCallStateReadAt = now
        self.records[pid] = current
        self.reportRecordingCommunicationModule()
        self.attemptConfirm(pid: pid, at: now)
        return true
    }

    /// A missing page signal is not a hangup. Keep only the duplicate suppression
    /// for the same room. A different room must earn its own native episode.
    private func reconcilePageOffer(previous: String?, current: CandidateRecord) {
        guard let previous, previous.hasPrefix("page:"), let key = current.windowEvidenceKey,
              let room = current.pageRoom
        else { return }
        let oldKey = "pid:\(current.pid)|\(previous)"
        let sameRoom = self.matchesRoom(room, record: current)
        if sameRoom == true, self.watchedRecording?.pid == current.pid,
           self.watchedRecording?.incarnation == current.incarnation, self.watchedRecording?.browserCallEvidenceKey == previous {
            self.watchedRecording?.browserCallEvidenceKey = key
        }
        self.records[current.pid]?.pageRoom = nil
        guard var offer = self.episodesByKey.removeValue(forKey: oldKey) else { return }
        if self.activeConsumedEpisodeKey == oldKey { self.activeConsumedEpisodeKey = nil }
        // Older signals carry no room fingerprint. Suppress a possible duplicate
        // on this service without transferring its prompt identity or permission.
        let withdraw = sameRoom != true && !offer.consumed
        let oldID = offer.id
        if sameRoom != false {
            offer.key = "pid:\(current.pid)|\(key)"
            if sameRoom == nil {
                offer.id = UUID()
                offer.consumed = true
            }
            if self.episodesByKey[offer.key] == nil { self.episodesByKey[offer.key] = offer }
        }
        if withdraw { self.onEpisodeInvalidated?(oldID) }
    }

    private func pollBrowserTabsIfDue(at now: Date, runGeneration: UInt64, immediate: Bool) async {
        for (pid, record) in self.records where record.tier == .browserTier2 {
            guard self.isCurrentRun(runGeneration), self.sampledRevision == self.inputRevision else { return }
            guard self.needsWindow(record) else { continue }
            // A manual capture may precede its first input. Pin the page restriction
            // before asking AX, which may already be looking at a different tab.
            if self.watchedRecording?.pid == pid, self.watchedRecording?.browserCallEvidenceKey == nil {
                self.observeChromeEnd(record, at: now)
            }
            // Prefer an independently observed AX call. A page alone can offer setup
            // but never authorizes capture or selects a source. A stale hint
            // cannot block current controls or prove a browser hangup.
            if record.windowEvidenceKey?.hasPrefix("page:") == true || self.pageSignals?.evidence(for: pid) == .ambiguous {
                if self.observePage(record, at: now) { continue }
            }
            // A new offer needs reliable audio. A slow read of a browser
            // that cannot confirm yet would also block the fresh audio wakeup.
            // Keep tracking existing calls, including a manually started one.
            if self.inputListening, self.audioQueryUnknown, self.watchedRecording?.pid != pid,
               self.recordingAwaitingCall == nil, !self.episodesByKey.values.contains(where: { $0.pid == pid }) {
                continue
            }
            let lastPoll = self.lastBrowserPollAt[pid]
            guard immediate || lastPoll.map({ now.timeIntervalSince($0) >= 2 }) ?? true else { continue }
            let url: BrowserTabURL?
            if self.inputListening, record.processAudioWasActive, !self.audioQueryUnknown,
               !self.ambiguousOwners.contains(pid), self.isBrowserDetectionEnabled() {
                url = await self.browserTabReader.inputOwnerTab(bundleIdentifier: record.bundleIdentifier, processID: pid)
            } else {
                url = await self.browserTabReader.frontmostTabURL(bundleIdentifier: record.bundleIdentifier, processID: pid)
            }
            guard self.isCurrentRun(runGeneration), self.inputRevision == self.sampledRevision, self.shouldObserve(record),
                  self.records[pid]?.incarnation == record.incarnation
            else { continue }
            if !immediate { self.lastBrowserPollAt[pid] = now }
            if record.pageRoom != nil, self.audioQueryUnknown || self.ambiguousOwners.contains(pid) ||
                (!record.processAudioWasActive && self.watchedRecording?.pid != pid) { continue }
            if url?.callState != .inCall, url?.communicationCallState != .inCall,
               self.observePage(record, at: self.clock.now()) { continue }
            if self.inputListening, url?.communicationModuleID == nil, url?.callState != .ended,
               url?.callState != .inCall, record.processAudioWasActive || self.watchedRecording?.pid == pid,
               self.workspaceEvents.frontmostProcessID == pid {
                await self.verifyGeneric(record, runGeneration: runGeneration)
                continue
            }
            self.records[pid]?.genericMatch = nil
            self.handleBrowserTabURL(url, pid: pid, bundleIdentifier: record.bundleIdentifier, at: self.clock.now())
        }
    }

    // MARK: - Workspace events

    func handleWorkspaceEvent(_ event: WorkspaceEvent, at now: Date) {
        if event.kind == .terminated && event.processID == self.pendingJoinPID
            || event.kind == .activated && event.processID != self.pendingJoinPID {
            self.observePendingJoin(nil)
        }
        if self.inputListening, event.kind == .activated, self.hasInputOwner {
            self.wakeForInput()
        }
        guard let tier = MeetingAppRegistry.tier(forBundleIdentifier: event.bundleIdentifier) else {
            if event.kind == .terminated, self.records[event.processID]?.bundleIdentifier == event.bundleIdentifier {
                self.records[event.processID] = nil
                self.lastLoggedRejectionByPID[event.processID] = nil
            }
            return
        }
        let watchesProcess = self.watchedRecording.map { $0.pid == event.processID && $0.bundleIdentifier == event.bundleIdentifier } == true
        guard watchesProcess || (tier == .nativeTier1 ? self.isNativeDetectionEnabled() : self.isBrowserDetectionEnabled()) else { return }

        switch event.kind {
        case .launched:
            self.armIfNeeded(pid: event.processID, bundleIdentifier: event.bundleIdentifier, tier: tier)
        case .activated:
            self.armIfNeeded(pid: event.processID, bundleIdentifier: event.bundleIdentifier, tier: tier)
            self.records[event.processID]?.lastFrontmostAt = now
            DebugLogger.shared.log("app-activated bundle=\(event.bundleIdentifier)", source: "MeetingAutoDetector")
        case .terminated:
            self.pageSignals?.forget(event.processID)
            self.records[event.processID] = nil
            self.lastLoggedRejectionByPID[event.processID] = nil
            self.lastBrowserPollAt[event.processID] = nil
            self.titleEnrichmentInFlight.remove(event.processID)
            self.titleEnrichmentGeneration[event.processID] = nil
        }
    }

    /// Backfill only arms known-running apps; it never seeds mic/frontmost timestamps. A backfilled
    /// app is only stamped frontmost later, at a mic edge while it is actually in front.
    func handleBackfill(_ events: [WorkspaceEvent]) {
        for event in events {
            guard let tier = MeetingAppRegistry.tier(forBundleIdentifier: event.bundleIdentifier) else { continue }
            self.armIfNeeded(pid: event.processID, bundleIdentifier: event.bundleIdentifier, tier: tier)
        }
    }

    private func armIfNeeded(pid: Int32, bundleIdentifier: String, tier: MeetingDetectionTier) {
        guard self.records[pid] == nil else { return }
        self.candidateIncarnation &+= 1
        self.records[pid] = CandidateRecord(
            incarnation: self.candidateIncarnation,
            pid: pid,
            bundleIdentifier: bundleIdentifier,
            tier: tier
        )
        DebugLogger.shared.log("record-armed bundle=\(bundleIdentifier)", source: "MeetingAutoDetector")
    }

    // MARK: - Mic activity

    private func clearDeviceAudioEvidence() {
        for pid in self.records.keys where self.records[pid]?.audioEvidenceSource == .device {
            self.records[pid]?.audioEvidenceAt = nil
            self.records[pid]?.audioEvidenceSource = nil
            if let bundleIdentifier = self.records[pid]?.bundleIdentifier {
                DebugLogger.shared.log("audio-evidence-end path=device bundle=\(bundleIdentifier)", source: "MeetingAutoDetector")
            }
        }
    }

    func handleMicEdge(_ edge: MicActivityEdge, at now: Date) {
        guard edge.isActive else {
            self.lastMicReleaseAt = now
            self.clearDeviceAudioEvidence()
            return
        }
        self.lastMicReleaseAt = nil
        let frontmostPID = self.workspaceEvents.frontmostProcessID
        for pid in self.records.keys {
            guard var record = self.records[pid] else { continue }
            // A browser the user has been sitting in for minutes (Calendar → Meet) never re-activates;
            // being in front at the moment the mic opens is equally strong evidence because the tab
            // URL still gates confirmation. Native apps keep the activation rule: Teams and Webex
            // windows persist all day and would otherwise confirm on any unrelated mic edge.
            if record.tier == .browserTier2, frontmostPID == pid, !self.isFrontmostNearEdge(record, edge: now) {
                record.lastFrontmostAt = now
                self.records[pid] = record
            }
            guard self.isFrontmostNearEdge(record, edge: now) else { continue }
            self.records[pid]?.audioEvidenceAt = now
            self.records[pid]?.audioEvidenceSource = .device
            DebugLogger.shared.log("audio-evidence-begin path=device bundle=\(record.bundleIdentifier)", source: "MeetingAutoDetector")
            self.attemptConfirm(pid: pid, at: now)
        }
    }

    func pollAudioProcessActivity(at now: Date) async {
        await self.pollAudioProcessActivity(at: now, expectedRunGeneration: nil)
    }

    private func pollAudioProcessActivity(at now: Date, expectedRunGeneration: UInt64?, immediate: Bool = false) async {
        guard !Task.isCancelled,
              expectedRunGeneration.map({ self.isCurrentRun($0) && (immediate || self.shouldPollAudio) }) ?? true
        else { return }
        let waiting = self.recordingAwaitingCall
        let incarnations = self.records.mapValues(\.incarnation)
        let revision = self.inputRevision
        let snapshot = MeetingAudioProcessResolver.resolvingOwners(await self.audioProcessActivity.snapshot())
        guard !Task.isCancelled, revision == self.inputRevision,
              expectedRunGeneration.map({ self.isCurrentRun($0) && (immediate || self.shouldPollAudio) }) ?? true
        else { return }
        self.noteWatchedBrowserMicrophone(snapshot, at: now)
        let observesInputs = self.inputListening
        let attributed = observesInputs ? snapshot.ownerActivity : MeetingAudioProcessResolver.activeOwnerInputByPID(snapshot: snapshot)
        guard snapshot.queryState == .valid, let activeInputByPID = attributed else {
            if !self.audioQueryUnknown {
                DebugLogger.shared.warning("audio-query-unavailable native confirmation paused", source: "MeetingAutoDetector")
            }
            self.audioQueryUnknown = true
            self.requestAudioRecovery()
            for (pid, incarnation) in incarnations where self.records[pid]?.incarnation == incarnation {
                self.records[pid]?.processAudioInactiveAt = nil
                if observesInputs, self.records[pid]?.windowLostAt != nil { self.records[pid]?.windowLostAt = now }
            }
            return
        }
        if self.audioQueryUnknown {
            self.cancelAudioRecovery()
            DebugLogger.shared.info("audio-query-recovered native activity reconciliation resumed", source: "MeetingAutoDetector")
        }
        self.audioQueryUnknown = false
        self.ambiguousOwners = snapshot.ambiguousOwners
        for pid in self.ambiguousOwners where self.records[pid] != nil {
            self.records[pid]?.processAudioInactiveAt = nil
            if observesInputs, self.records[pid]?.windowLostAt != nil { self.records[pid]?.windowLostAt = now }
        }
        if observesInputs {
            self.updateInputOwners(snapshot.owners, active: activeInputByPID, at: now)
        }
        let candidates = self.records.filter { pid, record in
            record.tier == .nativeTier1 && self.shouldObserve(record)
                && (incarnations[pid] == record.incarnation || incarnations[pid] == nil && observesInputs)
        }
        let waitingBrowsers = waiting == nil && !observesInputs ? [:] : self.records.filter { pid, record in
            record.tier == .browserTier2 && self.shouldObserve(record)
                && (incarnations[pid] == record.incarnation || incarnations[pid] == nil && observesInputs)
        }
        // Our own microphone is already open. A browser joining later may produce no new
        // device-wide edge, so use the existing process snapshot to attribute its input.
        let browserInputByPID = observesInputs ? activeInputByPID : waitingBrowsers.isEmpty ? nil : MeetingAudioProcessResolver.activeOwnerInputByPID(
            snapshot: snapshot, owning: MeetingAppRegistry.isBrowserApp(bundleIdentifier:)
        )
        for (pid, record) in waitingBrowsers {
            guard !self.ambiguousOwners.contains(pid),
                  observesInputs || waiting != nil && self.recordingAwaitingCall?.sessionID == waiting?.sessionID,
                  self.records[pid]?.incarnation == record.incarnation,
                  self.shouldObserve(record)
            else { continue }
            let active = browserInputByPID.map {
                Self.browserHoldsMicrophone(bundleIdentifier: record.bundleIdentifier, pid: pid, owners: snapshot.owners, inputByPID: $0) == true
            } == true
            if observesInputs {
                if active, self.workspaceEvents.frontmostProcessID == pid {
                    self.records[pid]?.lastFrontmostAt = now
                }
                self.handleAudioProcessActivity(active, pid: pid, at: now, confirm: false)
                continue
            }
            self.records[pid]?.processAudioWasActive = active
            self.records[pid]?.processAudioInactiveAt = active ? nil : now
            if active {
                self.records[pid]?.audioEvidenceAt = now
                self.records[pid]?.audioEvidenceSource = .process
                if self.workspaceEvents.frontmostProcessID == pid { self.records[pid]?.lastFrontmostAt = now }
            }
        }
        for (pid, record) in candidates {
            guard !Task.isCancelled, !self.ambiguousOwners.contains(pid),
                  expectedRunGeneration.map({ self.isCurrentRun($0) && self.shouldObserve(record) }) ?? true,
                  self.records[pid]?.incarnation == record.incarnation
            else { continue }
            let isActive = activeInputByPID[pid] != nil
            let hasInput = activeInputByPID[pid] == true
            guard !isActive || snapshot.owners.contains(where: { $0.processID == pid && $0.bundleIdentifier == record.bundleIdentifier }) else { continue }
            // Generic helpers often expose output-only media while the app is idle. Require
            // input for a new generic episode; an already-established episode is enough
            // to make output-only activity meaningful. Zoom's muted output-only path remains
            // supported because Zoom also requires an explicit meeting-window title.
            let hasEstablishedEpisode = self.episodesByKey.values.contains { $0.pid == pid }
            // The process behind our own recording stays established after its episode retires, so
            // a muted call that resumes still reads as audio. Only that process: a relaunched copy
            // playing a notification sound is not a call. We are busy recording, so this cannot
            // raise a start prompt.
            let isBehindOurRecording = self.watchedRecording.map { $0.pid == pid && $0.incarnation == record.incarnation } == true
            if isActive, !hasInput, record.bundleIdentifier != "us.zoom.xos", !hasEstablishedEpisode, !isBehindOurRecording {
                self.handleAudioProcessActivity(false, pid: pid, at: now, confirm: waiting == nil)
                continue
            }
            self.handleAudioProcessActivity(isActive, pid: pid, at: now, confirm: waiting == nil && !observesInputs)
        }
        // Consider the complete snapshot before choosing an end watch. Iteration order must
        // not select the first of two simultaneous calls.
        if !observesInputs, let waiting, self.recordingAwaitingCall?.sessionID == waiting.sessionID {
            for pid in Array(candidates.keys) + Array(waitingBrowsers.keys) {
                guard self.recordingAwaitingCall != nil else { break }
                self.attemptConfirm(pid: pid, at: now)
            }
        }
    }

    /// Only a verified owner gets a window check. An unrelated microphone edge
    /// must not be assigned to the browser that happens to be in front.
    private func updateInputOwners(_ owners: [MeetingProcessOwner], active: [Int32: Bool], at now: Date) {
        let front = self.workspaceEvents.frontmostProcessID
        self.hasInputOwner = false
        for owner in owners {
            let pid = owner.processID
            guard pid != ProcessInfo.processInfo.processIdentifier, let input = active[pid],
                  input || owner.bundleIdentifier == "us.zoom.xos" else { continue }
            let tier = MeetingAppRegistry.tier(forBundleIdentifier: owner.bundleIdentifier)
            guard tier == .browserTier2 ? self.isBrowserDetectionEnabled() : self.isNativeDetectionEnabled() else { continue }
            self.hasInputOwner = true
            if let tier {
                self.armIfNeeded(pid: pid, bundleIdentifier: owner.bundleIdentifier, tier: tier)
            } else if pid == front, self.records[pid] == nil {
                self.candidateIncarnation &+= 1
                self.records[pid] = CandidateRecord(incarnation: self.candidateIncarnation, pid: pid,
                    bundleIdentifier: owner.bundleIdentifier, tier: .nativeTier1, unregistered: true)
            }
            if pid == front, self.records[pid]?.bundleIdentifier == owner.bundleIdentifier {
                self.records[pid]?.lastFrontmostAt = now
            }
        }
    }

    private func verifyGeneric(_ candidate: CandidateRecord, runGeneration: UInt64) async {
        let pid = candidate.pid
        let waiting = self.recordingAwaitingCall.map {
            $0.bundleIdentifier == nil || $0.bundleIdentifier == candidate.bundleIdentifier
        } ?? false
        guard self.shouldObserve(candidate), self.activityGate.isIdle || self.watchedRecording?.pid == pid || waiting else { return }
        let match = await self.connectedWindow(for: candidate)
        guard self.isCurrentRun(runGeneration), self.sampledRevision == self.inputRevision,
              self.workspaceEvents.frontmostProcessID == pid, var record = self.records[pid],
              record.incarnation == candidate.incarnation, self.shouldObserve(record) else { return }
        let now = self.clock.now()
        guard let match, match.documentID == nil || self.isBrowserDetectionEnabled() else {
            if record.hasLiveWindow {
                record.hasLiveWindow = false
                record.windowLostAt = now
                self.records[pid] = record
            }
            return
        }
        if match.sameCall(as: record.genericMatch), var watched = self.watchedRecording,
           watched.pid == pid, watched.incarnation == record.incarnation,
           watched.browserCallEvidenceKey == record.windowEvidenceKey {
            // A muted microphone can release the stream while this call is still connected.
            let withdraw = watched.asked && !watched.silenced
            watched.browserMicReleasedAt = nil
            watched.asked = false
            self.watchedRecording = watched
            self.records[pid]?.processAudioInactiveAt = nil
            if withdraw { self.onStillRecordingNudgeWithdrawn?() }
        }
        guard record.processAudioWasActive else { return }
        record.genericMatch = match
        record.pageRoom = nil
        record.verifiedBrowserWindowID = nil
        record.hasLiveWindow = true
        record.windowLostAt = nil
        record.windowEvidenceAt = now
        record.windowEvidenceWindowID = match.windowID
        record.windowEvidenceKey = "call:\(match.windowID):\(match.documentID.map(String.init) ?? "native")"
        record.communicationModuleID = nil
        record.communicationCallState = .inCall
        record.communicationCallStateSources = []
        record.explicitCallEndedAt = nil
        self.records[pid] = record
        self.attemptConfirm(pid: pid, at: now)
    }

    private func connectedWindow(for record: CandidateRecord) async -> MeetingGenericCallMatch? {
        await self.windowSnapshotProvider.connectedWindow(
            processID: record.pid, bundleIdentifier: record.bundleIdentifier,
            browser: record.tier == .browserTier2, allowWeb: self.isBrowserDetectionEnabled()
        )
    }

    /// A web meeting is over when the browser lets go of the microphone, whichever tab is in front.
    /// Only a browser we saw holding the microphone during this recording can be read this way.
    private func noteWatchedBrowserMicrophone(_ snapshot: AudioProcessActivitySnapshot, at now: Date) {
        guard var watched = self.watchedRecording, watched.tier == .browserTier2 else { return }
        let owningBrowser = MeetingAppRegistry.parentBrowser(ofWebApp: watched.bundleIdentifier) ?? watched.bundleIdentifier
        let inputByPID = MeetingAudioProcessResolver.activeOwnerInputByPID(snapshot: snapshot) { $0 == owningBrowser }
        var inUse: Bool?
        if let inputByPID {
            func holdsMicrophone(_ bundleIdentifier: String, _ pid: Int32) -> Bool? {
                Self.browserHoldsMicrophone(bundleIdentifier: bundleIdentifier, pid: pid, owners: snapshot.owners, inputByPID: inputByPID)
            }
            if !self.isStillRunning(watched) {
                // The microphone alone could be a voice recorder page. It has to be on a meeting tab.
                self.follow(&watched, to: self.records.values.filter {
                    $0.bundleIdentifier == watched.bundleIdentifier && $0.tier == .browserTier2
                        && $0.hasLiveWindow && holdsMicrophone($0.bundleIdentifier, $0.pid) == true
                })
            }
            inUse = holdsMicrophone(watched.bundleIdentifier, watched.pid)
        }
        switch inUse {
        case true?:
            watched.browserMicUnknown = false
            watched.sawProcessAudio = true
            if watched.browserMicReleasedAt != nil { watched.browserMicResumedAfterRelease = true }
            watched.browserMicReleasedAt = nil
        case false?:
            watched.browserMicUnknown = false
            watched.browserMicResumedAfterRelease = false
            if watched.sawProcessAudio, watched.browserMicReleasedAt == nil { watched.browserMicReleasedAt = now }
        case nil:
            // Not readable is not a release. The quiet has to be seen again from the start.
            watched.browserMicUnknown = true
            watched.browserMicReleasedAt = nil
        }
        self.watchedRecording = watched
    }

    /// Whether a browser holds the microphone, or nil when that cannot be told. A web app records
    /// through the browser it runs in, and with two copies of that browser open there is no
    /// telling which one it is.
    private static func browserHoldsMicrophone(
        bundleIdentifier: String,
        pid: Int32,
        owners: [MeetingProcessOwner],
        inputByPID: [Int32: Bool]
    ) -> Bool? {
        guard let browser = MeetingAppRegistry.parentBrowser(ofWebApp: bundleIdentifier) else { return inputByPID[pid] == true }
        let browsers = owners.filter { $0.bundleIdentifier == browser }
        guard browsers.count == 1, let owner = browsers.first else { return nil }
        return inputByPID[owner.processID] == true
    }

    private func isStillRunning(_ watched: WatchedRecording) -> Bool {
        guard let record = self.records[watched.pid] else { return false }
        return watched.incarnation == nil || record.incarnation == watched.incarnation
    }

    /// The app behind the recording crashed or was restarted and is in a call again under a new
    /// process. Follow it, so the question can be taken back. Only one clear match of the same
    /// app is ever adopted.
    private func follow(_ watched: inout WatchedRecording, to relaunched: [CandidateRecord]) {
        guard relaunched.count == 1, let record = relaunched.first else { return }
        watched.pid = record.pid
        watched.incarnation = record.incarnation
        watched.sawProcessAudio = true
        watched.appGoneAt = nil
        DebugLogger.shared.log("end-of-meeting-watch-followed bundle=\(record.bundleIdentifier)", source: "MeetingAutoDetector")
    }

    func handleAudioProcessActivity(_ isActive: Bool, pid: Int32, at now: Date, confirm: Bool = true) {
        guard var record = self.records[pid], record.tier == .nativeTier1 || self.inputListening else { return }
        record.processAudioObserved = true
        if isActive, self.watchedRecording?.pid == pid, self.watchedRecording?.incarnation == record.incarnation {
            self.watchedRecording?.sawProcessAudio = true
        }
        if isActive, record.processAudioWasActive {
            // A continuous stream is still fresh evidence. Refreshing here allows a late window
            // snapshot/activation to confirm without synthesizing duplicate episodes.
            record.audioEvidenceAt = now
            record.audioEvidenceSource = .process
            record.processAudioInactiveAt = nil
            self.records[pid] = record
            if confirm { self.attemptConfirm(pid: pid, at: now) }
            return
        }
        if !isActive, !record.processAudioWasActive {
            // Inactivity must be continuously observed; an unknown snapshot resets this timer.
            if record.processAudioInactiveAt == nil { record.processAudioInactiveAt = now }
            self.records[pid] = record
            return
        }
        record.processAudioWasActive = isActive
        if isActive {
            record.processAudioInactiveAt = nil
            record.audioEvidenceAt = now
            record.audioEvidenceSource = .process
            self.records[pid] = record
            if !record.unregistered {
                DebugLogger.shared.log("audio-evidence-begin path=process bundle=\(record.bundleIdentifier)", source: "MeetingAutoDetector")
            }
            if confirm { self.attemptConfirm(pid: pid, at: now) }
        } else {
            record.processAudioInactiveAt = now
            record.previewSource = nil
            record.joinedFromPreview = false
            if record.audioEvidenceSource == .process {
                record.audioEvidenceAt = nil
                record.audioEvidenceSource = nil
            }
            self.records[pid] = record
            if !record.unregistered {
                DebugLogger.shared.log("audio-evidence-end path=process bundle=\(record.bundleIdentifier)", source: "MeetingAutoDetector")
            }
        }
    }

    private func isFrontmostNearEdge(_ record: CandidateRecord, edge: Date) -> Bool {
        guard let frontmostAt = record.lastFrontmostAt else { return false }
        let delta = edge.timeIntervalSince(frontmostAt)
        return delta >= -5 && delta <= Self.frontmostLeadSeconds
    }

    // MARK: - Window evidence (Tier 1)

    /// Use the same binding on the initial observation and the Start action.
    /// AX titles alone do not identify which of several windows owns a call.
    private func nativeWindows(_ pids: Set<Int32>) async -> [WindowSnapshot] {
        var windows = await self.windowSnapshotProvider.snapshot(interestPIDs: pids)
        guard self.inputListening, !Task.isCancelled else { return windows }
        for pid in pids where self.records[pid]?.bundleIdentifier == "us.zoom.xos" {
            let owned = windows.indices.filter { windows[$0].processID == pid && windows[$0].layer == 0 }
            // A call on another desktop is offscreen too. Require one exact
            // conference title in both CG and AX, never the generic "Zoom".
            let conferences = owned.filter {
                guard let title = windows[$0].title, title != "Zoom" else { return false }
                return MeetingAppRegistry.isZoomMeetingWindowTitle(title)
            }
            if conferences.count == 1, let index = conferences.first, !windows[index].isOnScreen,
               let title = windows[index].title, windows[index].communicationCallState != .inCall {
                let titles = await self.windowSnapshotProvider.titles(processID: pid)
                guard !Task.isCancelled, self.inputListening else { return [] }
                windows[index].corroboratedByAX = titles.filter {
                    $0 != "Zoom" && MeetingAppRegistry.isZoomMeetingWindowTitle($0)
                } == [title]
            }
            guard owned.count == 1, let index = owned.first, windows[index].title == nil,
                  windows[index].communicationCallState == nil || windows[index].communicationCallState == .indeterminate
            else { continue }
            let titles = await self.windowSnapshotProvider.titles(processID: pid)
            guard !Task.isCancelled, self.inputListening else { return [] }
            if titles.count == 1, let title = titles.first {
                windows[index].title = title
            }
        }
        return windows
    }

    func handleWindowSnapshot(_ snapshots: [WindowSnapshot], at now: Date, limitedTo: Set<Int32>? = nil) {
        for pid in self.records.keys where self.records[pid]?.tier == .nativeTier1 {
            guard limitedTo?.contains(pid) != false, self.records[pid]?.unregistered != true else { continue }
            guard let bundleIdentifier = self.records[pid]?.bundleIdentifier else { continue }
            let ownedWindows = snapshots.filter { $0.processID == pid && $0.layer == 0 }
            let matched = self.matchingNativeWindow(
                ownedWindows, bundleIdentifier: bundleIdentifier, current: self.records[pid]?.windowEvidenceWindowID
            )
            // The selected connected window owns the phase, even if a preview remains open.
            // Otherwise an earlier prejoin value can suppress the actual call indefinitely.
            let explicitWindows: [WindowSnapshot]
            if let matched, matched.communicationCallState.map({ $0 != .indeterminate }) == true { explicitWindows = [matched] }
            else { explicitWindows = ownedWindows.filter { $0.communicationCallState.map { $0 != .indeterminate } == true } }
            let explicit = explicitWindows.compactMap(\.communicationCallState)
            if Set(explicit).count == 1, let state = explicit.first {
                self.records[pid]?.communicationCallState = state
                self.records[pid]?.communicationCallStateSources = Set(explicitWindows.map { "win:\($0.windowID)" })
                if state == .ended {
                    if self.records[pid]?.explicitCallEndedAt == nil { self.records[pid]?.explicitCallEndedAt = now }
                } else { self.records[pid]?.explicitCallEndedAt = nil }
            } else if self.records[pid]?.communicationCallStateSources.isDisjoint(with: ownedWindows.map { "win:\($0.windowID)" }) == true {
                // The windows that showed the phase are gone, so it no longer describes this app.
                // A still open window keeps it: an unreadable preview has not been joined.
                self.records[pid]?.communicationCallState = nil
                self.records[pid]?.communicationCallStateSources = []
            }

            if !self.inputListening, matched == nil, bundleIdentifier == "us.zoom.xos",
               let unreadableWindow = ownedWindows.first(where: { $0.title == nil })
            {
                guard !self.titleEnrichmentInFlight.contains(pid) else { continue }
                self.titleEnrichmentInFlight.insert(pid)
                let generation = (self.titleEnrichmentGeneration[pid] ?? 0) &+ 1
                self.titleEnrichmentGeneration[pid] = generation
                let provider = self.windowSnapshotProvider
                Task { [weak self] in
                    let titles = await provider.titles(processID: pid)
                    guard let self else { return }
                    guard self.titleEnrichmentGeneration[pid] == generation else {
                        self.titleEnrichmentInFlight.remove(pid)
                        return
                    }
                    self.titleEnrichmentInFlight.remove(pid)
                    guard self.titleEnrichmentGeneration[pid] == generation,
                          let current = self.records[pid], current.bundleIdentifier == bundleIdentifier
                    else { return }
                    guard let title = titles.first(where: MeetingAppRegistry.isZoomMeetingWindowTitle) else {
                        self.publishHealth(titles.isEmpty ? .zoomWindowTitleUnreadable : .ready)
                        return
                    }
                    self.publishHealth(.ready)
                    self.handleWindowSnapshot(
                        ownedWindows.map { snapshot in
                            var enriched = snapshot
                            if snapshot.windowID == unreadableWindow.windowID { enriched.title = title }
                            return enriched
                        }, at: self.clock.now(), limitedTo: [pid]
                    )
                }
            }

            if let matched {
                if bundleIdentifier == "us.zoom.xos" { self.publishHealth(.ready) }
                let wasLiveWindow = self.records[pid]?.hasLiveWindow == true
                self.records[pid]?.hasLiveWindow = true
                self.records[pid]?.windowLostAt = nil
                self.records[pid]?.windowEvidenceAt = now
                self.records[pid]?.windowEvidenceKey = "win:\(matched.windowID)"
                self.records[pid]?.windowEvidenceWindowID = matched.windowID
                if !wasLiveWindow {
                    DebugLogger.shared.log("window-evidence-found bundle=\(bundleIdentifier)", source: "MeetingAutoDetector")
                }
                self.attemptConfirm(pid: pid, at: now)
            } else if self.records[pid]?.hasLiveWindow == true {
                self.records[pid]?.hasLiveWindow = false
                if self.records[pid]?.windowLostAt == nil {
                    self.records[pid]?.windowLostAt = now
                    DebugLogger.shared.log("window-evidence-lost bundle=\(bundleIdentifier)", source: "MeetingAutoDetector")
                }
            }
        }
    }

    /// Zoom requires a meeting/webinar-titled window (the home window never qualifies); Teams and
    /// Webex have no generically nameable meeting window, so presence + frontmost-at-edge is the
    /// whole attribution for them. Explicit call phases must name one window; otherwise the
    /// frontmost matching window is taken, as in the parent: Teams keeps its main window open
    /// beside the call window. The window already in use stays while it matches, so bringing
    /// another window of the same app to the front does not look like a new call.
    private func matchingNativeWindow(_ windows: [WindowSnapshot], bundleIdentifier: String, current: UInt32?) -> WindowSnapshot? {
        let explicit = windows.filter { $0.communicationCallState == .inCall || $0.communicationCallState == .onHold }
        if explicit.count == 1 { return explicit[0] }
        guard explicit.isEmpty else { return nil }
        // Persistent main windows and audio settings can run input and output.
        // Only Zoom has a legacy title rule that identifies an actual meeting.
        if self.inputListening, bundleIdentifier != "us.zoom.xos" { return nil }
        if self.inputListening, windows.contains(where: {
            $0.communicationCallState != nil && $0.communicationCallState != .indeterminate
        }) { return nil }
        let matching = windows.filter { window in
            // Zoom keeps a hidden "Zoom" window even on its Audio Settings
            // screen. A generic app name or offscreen title is not a meeting.
            if self.inputListening, (!window.isOnScreen && !window.corroboratedByAX) || window.title == "Zoom" { return false }
            return MeetingCommunicationModuleHost.matchesNativeWindow(window, bundleIdentifier: bundleIdentifier)
        }
        return matching.first { $0.windowID == current } ?? matching.first
    }

    private func publishHealth(_ health: Health) {
        guard self.lastHealth != health else { return }
        self.lastHealth = health
        DebugLogger.shared.log("detector-health=\(health.rawValue)", source: "MeetingAutoDetector")
        self.onHealthChanged?(health)
    }

    // MARK: - Browser evidence (Tier 2)

    private static func isLater(_ date: Date?, than other: Date?) -> Bool {
        guard let date, let other else { return false }
        return date > other
    }

    func handleBrowserTabURL(_ url: BrowserTabURL?, pid: Int32, bundleIdentifier: String, at now: Date) {
        if self.inputListening, var record = self.records[pid], record.processAudioWasActive {
            // A verified lobby followed by connected controls on the same
            // document is sufficient even if the user switched to taking notes.
            if let url, let module = url.communicationModuleID, let phase = url.communicationCallState {
                record.joinedFromPreview = phase == .inCall && (record.previewSource?.matches(url) == true ||
                    (record.joinedFromPreview && record.windowEvidenceKey == "url:\(url.host)\(url.path)"))
                record.previewSource = phase == .prejoin ? Preview(module: module, host: url.host, path: url.path) : nil
            } else if let url, var previous = record.previewSource, url.callState == .unknown, previous.matches(url) {
                if !previous.awaitingToolbar {
                    previous.awaitingToolbar = true
                    record.previewSource = previous
                    self.scheduleJoinChecks(pid)
                }
                record.joinedFromPreview = false
            } else {
                record.previewSource = nil
                record.joinedFromPreview = false
            }
            self.records[pid] = record
        }
        if let url {
            let source = "url:\(url.host)\(url.path)"
            let record = self.records[pid]
            if let state = url.communicationCallState, state != .indeterminate {
                self.records[pid]?.communicationCallState = state
                self.records[pid]?.communicationCallStateSources = [source]
                self.records[pid]?.communicationCallStateReadAt = now
            } else if record?.communicationCallStateSources.contains(source) == false
                || (record?.communicationCallState == .ended && url.callState != .ended
                    && Self.isLater(record?.audioEvidenceAt, than: record?.communicationCallStateReadAt))
            {
                // Another page or meeting: the phase read from the earlier one says nothing about it.
                // A recurring link reuses its address: new audio on a page that no longer shows
                // the end is the next call.
                self.records[pid]?.communicationCallState = nil
                self.records[pid]?.communicationCallStateSources = []
            }
            if let moduleID = url.communicationModuleID, url.communicationCallState == .inCall || url.communicationCallState == nil {
                self.records[pid]?.communicationModuleID = moduleID
                self.reportRecordingCommunicationModule()
            } else if url.callState == .ended || url.communicationCallState == .ended {
                self.records[pid]?.communicationModuleID = nil
            }
            self.noteBrowserCallState(url, pid: pid, bundleIdentifier: bundleIdentifier, at: now)
        }
        if let url, url.callState == .ended, MeetingBrowserCallEvidence.supports(url) || url.communicationModuleID != nil {
            self.records[pid]?.windowEvidenceAt = nil
            let key = "pid:\(pid)|url:\(url.host)\(url.path)"
            if let episode = self.episodesByKey[key], !episode.consumed {
                self.episodesByKey[key] = nil
                self.onEpisodeInvalidated?(episode.id)
            }
        }
        // A microphone in a browser cannot turn a parked URL or preview into a call.
        guard let url, url.hasLiveMeetingEvidence(bundleIdentifier: bundleIdentifier),
              !self.inputListening || url.callState == .inCall || url.communicationCallState == .inCall else {
            // Unreadable AXURL (nil) or the tab navigated off an in-call URL: fail closed and,
            // if this record had live evidence, start the loss clock so the episode can end.
            if self.records[pid]?.hasLiveWindow == true {
                self.records[pid]?.hasLiveWindow = false
                if self.records[pid]?.windowLostAt == nil {
                    self.records[pid]?.windowLostAt = now
                    DebugLogger.shared.log("window-evidence-lost bundle=\(bundleIdentifier)", source: "MeetingAutoDetector")
                }
            }
            return
        }
        let previous = self.records[pid]?.windowEvidenceKey
        let wasLiveWindow = self.records[pid]?.hasLiveWindow == true
        self.records[pid]?.windowEvidenceAt = now
        self.records[pid]?.windowEvidenceKey = "url:\(url.host)\(url.path)"
        self.records[pid]?.verifiedBrowserWindowID = url.verifiedWindowID
        self.records[pid]?.hasLiveWindow = true
        self.records[pid]?.windowLostAt = nil
        if let current = self.records[pid] { self.reconcilePageOffer(previous: previous, current: current) }
        if !wasLiveWindow {
            DebugLogger.shared.log("window-evidence-found bundle=\(bundleIdentifier)", source: "MeetingAutoDetector")
        }
        self.attemptConfirm(pid: pid, at: now)
    }

    private func noteBrowserCallState(_ url: BrowserTabURL, pid: Int32, bundleIdentifier: String, at now: Date) {
        guard MeetingBrowserCallEvidence.supports(url) || url.communicationModuleID != nil else { return }
        self.noteBrowserCallState(url.callState, key: "url:\(url.host)\(url.path)", pid: pid, bundleIdentifier: bundleIdentifier, at: now)
    }

    private func noteBrowserCallState(_ state: MeetingBrowserCallState, key: String, pid: Int32, bundleIdentifier: String, at now: Date) {
        guard var watched = self.watchedRecording, watched.tier == .browserTier2,
              watched.pid == pid, watched.bundleIdentifier == bundleIdentifier, self.isStillRunning(watched)
        else { return }
        let joinedReplacementCall = state == .inCall && watched.browserCallEvidenceKey != key
        if watched.needsBrowserEndProof, watched.browserCallEvidenceKey != key {
            // Releasing and reacquiring the browser input does not identify a room.
            // A post-call screen may be the first readable AX result after a page-only join.
            guard state != .unknown, key.hasPrefix("url:"), let page = watched.watchedPage,
                  page.matches(document: "https://" + String(key.dropFirst(4))) == true else {
                if state == .inCall {
                    watched.browserCallEndedAt = nil
                    watched.watchedPage = nil
                    self.watchedRecording = watched
                }
                return
            }
            watched.browserCallEvidenceKey = key
        } else if state == .inCall,
           watched.browserCallEvidenceKey == nil || watched.browserCallEndedAt != nil || watched.browserMicReleasedAt != nil || watched.browserMicResumedAfterRelease
        {
            watched.browserCallEvidenceKey = key
        }
        guard watched.browserCallEvidenceKey == key else { return }
        var shouldWithdraw = false
        switch state {
        case .ended:
            if watched.browserCallEndedAt == nil {
                watched.browserCallEndedAt = now
                DebugLogger.shared.log("browser-call-state=ended evidence=post-call-page bundle=\(bundleIdentifier)", source: "MeetingAutoDetector")
            }
        case .inCall:
            watched.browserMicResumedAfterRelease = false
            if watched.browserCallEndedAt != nil || joinedReplacementCall || watched.browserMicReleasedAt != nil {
                // A connected tab can release its microphone while muted. Require another
                // full grace period without positive call evidence before asking again.
                watched.browserMicReleasedAt = nil
                shouldWithdraw = watched.asked && !watched.silenced
                watched.asked = false
            }
            watched.browserCallEndedAt = nil
        case .unknown:
            break // A failed read or a tab switch cannot undo a positive post-call observation.
        }
        self.watchedRecording = watched
        if shouldWithdraw { self.onStillRecordingNudgeWithdrawn?() }
    }

    // MARK: - Confirm + episode lifecycle

    private func attemptConfirm(pid: Int32, at now: Date) {
        if self.pendingConfirmations != nil {
            self.pendingConfirmations?[pid] = self.records[pid]?.incarnation
            return
        }
        guard let record = self.records[pid],
              record.tier == .nativeTier1 ? self.isNativeDetectionEnabled() : self.isBrowserDetectionEnabled(),
              let audioEvidenceAt = record.audioEvidenceAt,
              let audioEvidenceSource = record.audioEvidenceSource,
              let windowEvidenceAt = record.windowEvidenceAt,
              let evidenceKey = record.windowEvidenceKey
        else { return }
        if self.inputListening {
            guard !self.ambiguousOwners.contains(pid), self.sampledRevision == self.inputRevision,
                  !self.disarmed, record.processAudioWasActive,
                  record.hasLiveWindow, self.pageEvidenceIsCurrent(record), !self.audioQueryUnknown else { return }
        }
        if record.tier == .nativeTier1, self.audioQueryUnknown {
            return // a transient HAL failure is not an inactive edge, but cannot confirm anew
        }
        guard now.timeIntervalSince(audioEvidenceAt) <= Self.confirmDeadlineSeconds else {
            self.logConfirmRejected("deadline", record: record)
            return
        }
        guard abs(windowEvidenceAt.timeIntervalSince(audioEvidenceAt)) <= Self.coincidenceWindowSeconds else {
            self.logConfirmRejected("coincidence", record: record)
            return
        }
        let frontmostPasses = audioEvidenceSource == .process ? record.lastFrontmostAt != nil : self.isFrontmostNearEdge(record, edge: audioEvidenceAt)
        // A verified, uniquely identified Zoom meeting can start minimized.
        // Unknown clients still require a foreground toolbar.
        let identifiedZoom = self.inputListening && audioEvidenceSource == .process
            && record.bundleIdentifier == "us.zoom.xos" && record.hasLiveWindow
        let joinedInBrowser = self.inputListening && audioEvidenceSource == .process &&
            record.tier == .browserTier2 && (record.joinedFromPreview || record.verifiedBrowserWindowID != nil || self.browserObservation(for: pid) != nil)
            && record.communicationCallState == .inCall
        guard frontmostPasses || identifiedZoom || joinedInBrowser else {
            self.logConfirmRejected("frontmost", record: record)
            return
        }

        guard record.communicationCallState != .prejoin, record.communicationCallState != .ringing,
              record.communicationCallState != .onHold, record.communicationCallState != .ended else { return }
        // A manually started recording can precede the call. Attach its end observation
        // independently of prompt admission: recording itself makes the activity gate busy.
        if let waiting = self.recordingAwaitingCall {
            // A page may not start a recording or choose its source. Here the person has already
            // started one, and the page only names the call whose end is worth asking about.
            guard !self.audioQueryUnknown, record.processAudioWasActive else { return }
            let candidates = self.records.values.filter {
                (waiting.bundleIdentifier == nil || $0.bundleIdentifier == waiting.bundleIdentifier)
                    && ($0.tier == .nativeTier1 ? self.isNativeDetectionEnabled() : self.isBrowserDetectionEnabled())
                    && $0.hasLiveWindow && $0.windowEvidenceKey != nil
                    && $0.processAudioWasActive && $0.audioEvidenceAt != nil && $0.processAudioInactiveAt == nil
            }
            if candidates.count == 1, candidates.first?.pid == pid {
                self.recordingStarted(sessionID: waiting.sessionID, application: MeetingApplicationIdentity(
                    bundleIdentifier: record.bundleIdentifier, processID: pid, displayName: record.bundleIdentifier
                ))
            }
            return
        }

        let readiness = self.activityGate.preflightState()
        guard readiness != .busy else {
            self.logConfirmRejected("busy", record: record)
            return
        }

        let episodeKey = "pid:\(pid)|\(evidenceKey)"
        if var existingEpisode = self.episodesByKey[episodeKey] {
            if !existingEpisode.duplicateEpisodeRejectionLogged {
                self.logConfirmRejected("duplicate-episode", record: record)
                existingEpisode.duplicateEpisodeRejectionLogged = true
                self.episodesByKey[episodeKey] = existingEpisode
            }
            return
        }
        guard (self.dismissedBundleUntil[record.bundleIdentifier].map { $0 > now }) != true else {
            self.logConfirmRejected("bundle-suppressed", record: record)
            return
        }

        let episode = Episode(
            id: UUID(),
            pid: pid,
            bundleIdentifier: record.bundleIdentifier,
            tier: record.tier,
            key: episodeKey,
            windowID: record.tier == .nativeTier1 ? record.windowEvidenceWindowID : nil,
            confirmedAt: now,
            browserWindowID: record.verifiedBrowserWindowID,
            setupOnly: self.requiresExplicitSetup(record)
        )
        self.episodesByKey[episodeKey] = episode
        self.lastLoggedRejectionByPID[pid] = nil

        DebugLogger.shared.log("preflight-state=\(Self.readinessToken(readiness)) bundle=\(record.bundleIdentifier)", source: "MeetingAutoDetector")
        guard readiness != .busy else {
            return
        }
        DebugLogger.shared.log("confirm-accepted bundle=\(record.bundleIdentifier)", source: "MeetingAutoDetector")
        DebugLogger.shared.log("prompt-requested bundle=\(record.bundleIdentifier)", source: "MeetingAutoDetector")
        let cta: PromptCTA = readiness == .ready && !episode.setupOnly ? .record : .setup
        if self.inputListening, !self.records.values.contains(where: { $0.processAudioWasActive && !$0.hasLiveWindow }) {
            self.retryInput?.cancel()
            self.retryInput = nil
        }
        self.onPromptRequested?(PromptRequest(
            episodeID: episode.id,
            bundleIdentifier: episode.bundleIdentifier,
            pid: pid,
            tier: episode.tier,
            cta: cta,
            serviceName: self.browserObservation(for: pid).flatMap {
                MeetingCommunicationModuleHost.snapshot.registration(id: $0.provider)?.module.descriptor.displayName
            } ?? Self.serviceName(forEvidenceKey: evidenceKey),
            communicationModuleID: record.communicationModuleID
                ?? MeetingCommunicationModuleHost.nativeModuleID(bundleIdentifier: record.bundleIdentifier),
            browserCallEvidence: evidenceKey.hasPrefix("url:") ? String(evidenceKey.dropFirst(4)) : nil
        ))
    }

    private func logConfirmRejected(_ reason: String, record: CandidateRecord) {
        // Diagnostics follow reason changes; prompt admission still runs on every event.
        // These slots share the candidate lifetime and never mutate source-selection state.
        guard self.lastLoggedRejectionByPID[record.pid] != reason else { return }
        self.lastLoggedRejectionByPID[record.pid] = reason
        self.rejectionLogger("confirm-rejected reason=\(reason) bundle=\(record.bundleIdentifier)")
    }

    private static func readinessToken(_ state: DetectionPreflightState) -> String {
        switch state {
        case .ready: return "ready"
        case .busy: return "busy"
        case let .needsSetup(reason): return "setup-\(reason.rawValue)"
        }
    }

    // MARK: - Prompt outcomes

    enum StartError: LocalizedError, Equatable {
        case cannotStart

        var errorDescription: String? {
            "Can't start recording right now."
        }
    }

    func canStart(episodeID: UUID) -> Bool {
        guard let episode = self.episodesByKey.values.first(where: { $0.id == episodeID }),
              !episode.consumed, !episode.setupOnly
        else { return false }
        if self.audioProcessActivity.inputEvents != nil {
            guard self.inputListening, !self.disarmed, !self.audioQueryUnknown, !self.ambiguousOwners.contains(episode.pid),
                  self.committedRevision == self.inputRevision,
                  let record = self.records[episode.pid], self.shouldObserve(record),
                  record.bundleIdentifier == episode.bundleIdentifier,
                  episode.browserWindowID == nil || episode.browserWindowID == record.verifiedBrowserWindowID,
                  record.processAudioWasActive, record.hasLiveWindow, !self.requiresExplicitSetup(record),
                  episode.key == "pid:\(record.pid)|\(record.windowEvidenceKey ?? "")" else { return false }
        }
        return self.activityGate.preflightState() == .ready
    }

    /// A user may have switched to another document while the source was being prepared.
    func verifyStart(episodeID: UUID) async -> Bool {
        guard self.canStart(episodeID: episodeID),
              let episode = self.episodesByKey.values.first(where: { $0.id == episodeID }) else { return false }
        guard self.inputListening, let record = self.records[episode.pid] else { return true }
        let revision = self.inputRevision
        if let generic = record.genericMatch {
            let current = await self.connectedWindow(for: record)
            guard generic.sameCall(as: current), generic.documentID == nil || self.isBrowserDetectionEnabled() else { return false }
        } else if record.tier == .browserTier2 {
            guard let url = await self.browserTabReader.inputOwnerTab(bundleIdentifier: record.bundleIdentifier, processID: record.pid),
                  episode.browserWindowID == nil || episode.browserWindowID == url.verifiedWindowID,
                  url.callState == .inCall || url.communicationCallState == .inCall,
                  record.windowEvidenceKey == "url:\(url.host)\(url.path)" else { return false }
        } else {
            let windows = await self.nativeWindows([record.pid])
            guard let current = self.matchingNativeWindow(
                windows.filter { $0.processID == record.pid && $0.layer == 0 },
                bundleIdentifier: record.bundleIdentifier, current: episode.windowID
            ), current.windowID == episode.windowID, current.communicationCallState != .onHold else { return false }
        }
        return revision == self.inputRevision && self.records[record.pid]?.incarnation == record.incarnation
            && self.canStart(episodeID: episodeID)
    }

    /// Adopt after recording has actually started. Skips preflight because the live
    /// recording itself would fail the idle gate. Re-adopts timeout-consumed episodes so
    /// the live session still owns the key and clears the dismissal counter.
    func adoptStartedEpisode(episodeID: UUID) {
        guard let key = self.episodesByKey.first(where: { $0.value.id == episodeID })?.key,
              var episode = self.episodesByKey[key]
        else {
            DebugLogger.shared.log("end-of-meeting-watch-not-attached reason=episode-retired", source: "MeetingAutoDetector")
            return
        }
        episode.consumed = true
        self.episodesByKey[key] = episode
        self.activeConsumedEpisodeKey = key
        self.dismissalTimestamps.removeAll()
        let record = self.records[episode.pid]
        // The shared recording-state observer may already have attached this session.
        // Consuming its start prompt must not reset a pending or dismissed end question.
        if let watched = self.watchedRecording,
           watched.pid == episode.pid, watched.bundleIdentifier == episode.bundleIdentifier,
           watched.incarnation == record?.incarnation
        { return }
        self.watchedRecording = WatchedRecording(
            pid: episode.pid,
            bundleIdentifier: episode.bundleIdentifier,
            tier: episode.tier,
            incarnation: record?.incarnation,
            sawProcessAudio: record?.processAudioWasActive == true,
            browserCallEvidenceKey: record?.windowEvidenceKey
        )
        if let record { self.observeChromeEnd(record, at: self.clock.now()) }
        self.lastEndWatchStatus = nil
        DebugLogger.shared.log("end-of-meeting-watch-started path=prompt bundle=\(episode.bundleIdentifier)", source: "MeetingAutoDetector")
    }

    /// Wait for positive call evidence while preserving the recording's chosen capture scope.
    func awaitDetectedCall(sessionID: MeetingSessionID, applicationBundleIdentifier: String?) {
        guard self.watchedRecording?.sessionID != sessionID else { return }
        if let waiting = self.recordingAwaitingCall,
           waiting.sessionID == sessionID, waiting.bundleIdentifier == applicationBundleIdentifier { return }
        self.recordingStopped()
        if let applicationBundleIdentifier, MeetingAppRegistry.tier(forBundleIdentifier: applicationBundleIdentifier) == nil { return }
        self.recordingAwaitingCall = AwaitingCall(sessionID: sessionID, bundleIdentifier: applicationBundleIdentifier)
        self.restrictPendingEndWatch()
        DebugLogger.shared.log("end-of-meeting-watch-waiting bundle=\(applicationBundleIdentifier ?? "any")", source: "MeetingAutoDetector")
        let now = self.clock.now()
        for pid in Array(self.records.keys) {
            guard self.recordingAwaitingCall != nil else { break }
            self.attemptConfirm(pid: pid, at: now)
        }
    }

    /// A muted tab can predate both the audio owner and the detector's PID record.
    /// Its disappearance does not nominate the next meeting in the same browser.
    private func restrictPendingEndWatch() {
        guard let waiting = self.recordingAwaitingCall, waiting.restriction == nil,
              waiting.bundleIdentifier == nil || waiting.bundleIdentifier == "com.google.Chrome",
              self.isBrowserDetectionEnabled() else { return }
        self.recordingAwaitingCall?.restriction = self.pageSignals?.endRestriction()
    }

    /// Called for every real recording, including manual and menu-bar starts. This observes
    /// the explicitly captured app; it never confirms an episode or changes capture/source state.
    func recordingStarted(sessionID: MeetingSessionID, application: MeetingApplicationIdentity?) {
        guard self.watchedRecording?.sessionID != sessionID else { return }
        var confirmedPage: MeetingBrowserSignal.Room?
        if let waiting = self.recordingAwaitingCall, waiting.sessionID == sessionID, let restriction = waiting.restriction {
            // Also guard a later automatic target delivered by AppServices. The first
            // page is only a veto, never permission to monitor an idle application.
            guard case let .page(pid, room) = restriction, application?.processID == pid,
                  application?.bundleIdentifier == "com.google.Chrome", self.isBrowserDetectionEnabled(),
                  let record = self.records[pid], record.bundleIdentifier == application?.bundleIdentifier,
                  !self.audioQueryUnknown, !self.ambiguousOwners.contains(pid), record.processAudioWasActive,
                  record.hasLiveWindow, record.communicationCallState == .inCall,
                  record.conflictedPage == nil, let source = self.pageSignals else { return }
            let current = source.endRestriction()
            let samePage = record.pageRoom == room && current == restriction
            let sameWindow = self.matchesRoom(room, record: record) == true
            guard samePage || sameWindow else { return }
            if let current, current != restriction {
                guard case let .page(otherPID, otherRoom) = current, otherPID == pid,
                      sameWindow, self.matchesRoom(otherRoom, record: record) == true else { return }
            }
            guard !source.ended(room, pid: pid) || current != nil else { return }
            confirmedPage = room
        }
        self.recordingAwaitingCall = nil
        guard let application, let pid = application.processID, pid > 0,
              let tier = MeetingAppRegistry.tier(forBundleIdentifier: application.bundleIdentifier)
                ?? self.records[pid].flatMap({ $0.bundleIdentifier == application.bundleIdentifier && $0.genericMatch != nil ? $0.tier : nil })
        else {
            self.recordingStopped()
            return
        }
        self.armIfNeeded(pid: pid, bundleIdentifier: application.bundleIdentifier, tier: tier)
        guard let record = self.records[pid], record.bundleIdentifier == application.bundleIdentifier else {
            self.recordingStopped()
            return
        }
        // An explicit end seen before this recording belongs to an earlier call. A call that is
        // still showing its end is read again at the next window snapshot.
        self.records[pid]?.explicitCallEndedAt = nil
        if var watched = self.watchedRecording,
           watched.sessionID == nil, watched.pid == pid,
           watched.bundleIdentifier == application.bundleIdentifier, watched.incarnation == record.incarnation
        {
            watched.sessionID = sessionID
            self.watchedRecording = watched
        } else {
            if self.watchedRecording?.asked == true, self.watchedRecording?.silenced == false {
                self.onStillRecordingNudgeWithdrawn?()
            }
            self.watchedRecording = WatchedRecording(
                sessionID: sessionID,
                pid: pid,
                bundleIdentifier: application.bundleIdentifier,
                tier: tier,
                incarnation: record.incarnation,
                sawProcessAudio: record.processAudioWasActive,
                browserCallEvidenceKey: record.windowEvidenceKey
            )
            self.lastEndWatchStatus = nil
        }
        if let confirmedPage {
            self.watchedRecording?.needsBrowserEndProof = true
            self.watchedRecording?.watchedPage = confirmedPage
        }
        DebugLogger.shared.log("end-of-meeting-watch-started bundle=\(application.bundleIdentifier)", source: "MeetingAutoDetector")
        self.observeChromeEnd(record, at: self.clock.now())
        self.reportRecordingCommunicationModule()
    }

    private func reportRecordingCommunicationModule() {
        guard let watched = self.watchedRecording, let sessionID = watched.sessionID,
              let moduleID = self.records[watched.pid]?.communicationModuleID
                ?? MeetingCommunicationModuleHost.nativeModuleID(bundleIdentifier: watched.bundleIdentifier)
        else { return }
        self.onRecordingCommunicationModuleIdentified?(sessionID, moduleID)
    }

    /// Our recording is over, however it ended. Nothing is left to ask about.
    func recordingStopped(reason: String = "recording-stopped") {
        let shouldWithdraw = self.watchedRecording?.asked == true && self.watchedRecording?.silenced == false
        if let watched = self.watchedRecording {
            DebugLogger.shared.log("end-of-meeting-watch-stopped reason=\(reason) bundle=\(watched.bundleIdentifier)", source: "MeetingAutoDetector")
        }
        self.watchedRecording = nil
        self.recordingAwaitingCall = nil
        self.lastEndWatchStatus = nil
        if shouldWithdraw { self.onStillRecordingNudgeWithdrawn?() }
    }

    var pendingEndConfirmationSessionID: MeetingSessionID? {
        guard let watched = self.watchedRecording, watched.asked, !watched.silenced else { return nil }
        return watched.sessionID
    }

    /// Re-evaluate observed evidence at expiry; never perform hardware queries from the countdown.
    func canStopAfterEndConfirmation(sessionID: MeetingSessionID) -> Bool {
        guard self.pendingEndConfirmationSessionID == sessionID else { return false }
        self.evaluateEndOfMeeting(at: self.clock.now())
        return self.pendingEndConfirmationSessionID == sessionID
    }

    /// The user closed the "Meeting ended?" question without stopping.
    func stillRecordingNudgeDismissed(sessionID: MeetingSessionID? = nil) {
        if let sessionID, self.watchedRecording?.sessionID != sessionID { return }
        self.watchedRecording?.silenced = true
        if let watched = self.watchedRecording {
            self.logEndWatchStatus("dismissed-by-user", bundleIdentifier: watched.bundleIdentifier)
        }
    }

    private func logEndWatchStatus(_ status: String, bundleIdentifier: String) {
        guard self.lastEndWatchStatus != status else { return }
        self.lastEndWatchStatus = status
        DebugLogger.shared.log("end-of-meeting-watch state=\(status) bundle=\(bundleIdentifier)", source: "MeetingAutoDetector")
    }

    /// Atomic gate re-check + single-shot consume. Returns false if the episode is unknown,
    /// already consumed, or the gate no longer passes — callers must not proceed with Start.
    @discardableResult
    func startTapped(episodeID: UUID) -> Bool {
        guard self.canStart(episodeID: episodeID) else { return false }
        self.adoptStartedEpisode(episodeID: episodeID)
        return true
    }

    func resolvedTarget(for episodeID: UUID) -> ResolvedTarget? {
        guard let episode = self.episodesByKey.values.first(where: { $0.id == episodeID }), !episode.setupOnly else { return nil }
        return ResolvedTarget(bundleIdentifier: episode.bundleIdentifier, pid: episode.pid, windowID: episode.windowID)
    }

    private func publishAutomaticTarget() {
        let eligible = self.episodesByKey.values.filter { episode in
            guard !episode.setupOnly else { return false }
            if self.inputListening {
                guard !self.audioQueryUnknown, !self.ambiguousOwners.contains(episode.pid),
                      self.committedRevision == self.inputRevision,
                      self.records[episode.pid]?.processAudioWasActive == true else { return false }
            }
            guard self.isNativeDetectionEnabled(),
                  episode.tier == .nativeTier1 || self.isBrowserDetectionEnabled(),
                  let record = self.records[episode.pid],
                  record.bundleIdentifier == episode.bundleIdentifier,
                  episode.browserWindowID == nil || episode.browserWindowID == record.verifiedBrowserWindowID,
                  episode.key == "pid:\(episode.pid)|\(record.windowEvidenceKey ?? "")",
                  record.hasLiveWindow, !self.requiresExplicitSetup(record),
                  record.processAudioInactiveAt == nil
            else { return false }
            return true
        }
        // Ambiguity requires an explicit source, never arbitrary dictionary order.
        let target = eligible.count == 1 ? eligible.first.map {
            ResolvedTarget(bundleIdentifier: $0.bundleIdentifier, pid: $0.pid, windowID: $0.windowID)
        } : nil
        guard target != self.automaticTarget else { return }
        self.automaticTarget = target
        self.onAutomaticTargetChanged?(target)
    }

    /// Explicit "X" dismiss: suppresses the bundle for 30 minutes and counts toward the rolling
    /// 14-day counter. A 20s auto-dismiss timeout must call `timeoutDismissed` instead.
    func dismissTapped(episodeID: UUID, at now: Date) {
        guard let key = self.episodesByKey.first(where: { $0.value.id == episodeID })?.key,
              var episode = self.episodesByKey[key], !episode.consumed
        else { return }
        episode.consumed = true
        self.episodesByKey[key] = episode

        self.dismissedBundleUntil[episode.bundleIdentifier] = now.addingTimeInterval(Self.dismissalSuppressionSeconds)
        self.dismissalTimestamps.append(now)
        self.dismissalTimestamps.removeAll { now.timeIntervalSince($0) > Self.rollingDismissalWindowSeconds }
        if self.dismissalTimestamps.count >= Self.dismissalCountThreshold {
            self.onSuggestDisablingAutoDetect?()
        }
    }

    /// 20s auto-dismiss: consumes the episode (no re-prompt into the same meeting) but does NOT
    /// suppress the bundle and does NOT count toward the dismissal counter.
    func timeoutDismissed(episodeID: UUID) {
        guard let key = self.episodesByKey.first(where: { $0.value.id == episodeID })?.key,
              var episode = self.episodesByKey[key], !episode.consumed
        else { return }
        episode.consumed = true
        self.episodesByKey[key] = episode
    }

    // MARK: - Tick — grace, release, episode teardown, still-recording nudge

    func tick(at now: Date) {
        defer { self.publishAutomaticTarget() }
        for pid in self.records.keys {
            guard var record = self.records[pid] else { continue }
            if let windowLostAt = record.windowLostAt, now.timeIntervalSince(windowLostAt) > Self.windowLossGraceSeconds {
                record.windowEvidenceAt = nil
                // Preserve only the opaque suppression key for the original episode.
                // It is not live evidence. Reconnect must not create a second offer.
                if record.windowEvidenceKey?.hasPrefix("page:") != true ||
                    now.timeIntervalSince(windowLostAt) >= Self.micReleaseEpisodeEndSeconds {
                    record.windowEvidenceKey = nil
                    record.pageRoom = nil
                }
                record.windowEvidenceWindowID = nil
            }
            self.records[pid] = record
        }

        self.evaluateEndOfMeeting(at: now)

        // Uniform episode-end eviction (window/URL evidence gone ≥60s, or the app quit) applies
        // even to a consumed episode still backing our own live recording — that IS episode end,
        // e.g. the "stop mid-call, keep talking" rule: the episode stays consumed for as long as
        // the meeting's own evidence persists, never merely because our recording stopped.
        // Mic release ≥60s ends episodes too — Teams/Webex main windows persist after a call, so
        // window loss alone would keep their episodes alive (and back-to-back meetings silent) forever.
        for (key, episode) in self.episodesByKey {
            let ended: Bool
            if let record = self.records[episode.pid] {
                let windowGone = record.windowLostAt.map { now.timeIntervalSince($0) >= Self.micReleaseEpisodeEndSeconds } == true
                let processAudioInactiveLongEnough = !self.audioQueryUnknown &&
                    (record.processAudioInactiveAt.map { now.timeIntervalSince($0) >= Self.micReleaseEpisodeEndSeconds } == true)
                // A global mic release can belong to another app/device transition. Process
                // audio is app-specific and therefore wins over that global signal.
                let micReleasedLongEnough = (record.processAudioObserved || (record.tier == .nativeTier1 && self.audioQueryUnknown)) ? false :
                    (self.lastMicReleaseAt.map { now.timeIntervalSince($0) >= Self.micReleaseEpisodeEndSeconds } == true)
                // A stalled owner query plus a missing AX tree is not a hangup.
                // Keep the suppression key but never allow Start on stale evidence.
                let uncertain = self.inputListening && (self.audioQueryUnknown || self.ambiguousOwners.contains(episode.pid))
                ended = !uncertain && (windowGone || micReleasedLongEnough || processAudioInactiveLongEnough)
            } else {
                ended = true // the app quit
            }
            guard ended else { continue }
            self.episodesByKey[key] = nil
            if key == self.activeConsumedEpisodeKey { self.activeConsumedEpisodeKey = nil }
            if !episode.consumed {
                self.onEpisodeInvalidated?(episode.id)
            }
            DebugLogger.shared.log("episode-ended bundle=\(episode.bundleIdentifier)", source: "MeetingAutoDetector")
        }

        // The loss time is kept only for the episode and the recording it can end. Left behind,
        // it would keep evidence collection, and the browser's Accessibility reads, running after the call.
        for pid in Array(self.records.keys) {
            guard let lostAt = self.records[pid]?.windowLostAt, now.timeIntervalSince(lostAt) > Self.windowLossGraceSeconds,
                  !self.episodesByKey.values.contains(where: { $0.pid == pid }), self.watchedRecording?.pid != pid
            else { continue }
            self.records[pid]?.windowLostAt = nil
        }
    }

    /// An expired page is neither an end nor permission to follow a different tab.
    /// Retain only the identity of a connected page that belongs to this recording.
    private func observeChromeEnd(_ record: CandidateRecord, at now: Date) {
        guard var watched = self.watchedRecording, watched.bundleIdentifier == "com.google.Chrome",
              watched.pid == record.pid, watched.incarnation == record.incarnation else { return }
        if record.conflictedPage != nil || (record.communicationModuleID == "google-meet" && record.communicationCallState == .inCall) {
            watched.needsBrowserEndProof = true
        }
        switch self.pageSignals?.evidence(for: record.pid) ?? .absent {
        case .connected(let signal):
            watched.browserCallEndedAt = nil
            if watched.browserCallEvidenceKey == nil, !watched.needsBrowserEndProof || watched.watchedPage == signal.room {
                if record.hasLiveWindow, record.windowEvidenceKey == signal.key {
                    watched.browserCallEvidenceKey = signal.key
                } else if !record.hasLiveWindow, record.processAudioWasActive || (signal.mute == .muted && signal.room.tag != nil) {
                    // Only this page or a matching AX room may end the recording.
                    // This is not a live window, a start offer or a microphone grant.
                    watched.watchedPage = signal.room
                }
            }
            watched.needsBrowserEndProof = true
            let key = watched.browserCallEvidenceKey ?? ""
            let samePage = key.isEmpty ? watched.watchedPage == signal.room
                : key == signal.key && (watched.watchedPage == nil || watched.watchedPage == signal.room)
            let sameRoom = key.hasPrefix("url:") && signal.room.matches(document: "https://" + String(key.dropFirst(4))) == true
            // A competing document cancels the countdown. Do not let its departure
            // revive the old page's cached end or attach its own end by PID alone.
            watched.watchedPage = samePage || sameRoom ? signal.room : nil
        case .ambiguous:
            watched.needsBrowserEndProof = true
            watched.browserCallEndedAt = nil
            watched.watchedPage = nil
        case .absent:
            if let page = watched.watchedPage, self.pageSignals?.ended(page, pid: record.pid) == true,
               watched.browserCallEndedAt == nil {
                watched.browserCallEndedAt = now
            }
        }
        self.watchedRecording = watched
    }

    /// The question starts a countdown. Loss of a Chrome page, focus or microphone
    /// must not authorize stopping a recording of a known room.
    private func evaluateEndOfMeeting(at now: Date) {
        if let pid = self.watchedRecording?.pid, let record = self.records[pid] { self.observeChromeEnd(record, at: now) }
        guard var watched = self.watchedRecording, !watched.silenced else { return }
        if watched.tier == .nativeTier1, !self.isStillRunning(watched) {
            self.follow(&watched, to: self.records.values.filter {
                $0.bundleIdentifier == watched.bundleIdentifier && $0.tier == .nativeTier1 && $0.processAudioWasActive && $0.hasLiveWindow
            })
        }
        let askAt: Date?
        var audioUnknown = false
        if let record = self.records[watched.pid], self.isStillRunning(watched) {
            watched.appGoneAt = nil
            var moments: [Date] = []
            if record.communicationCallState == .onHold || record.communicationCallState == .prejoin
                || record.communicationCallState == .ringing {
                let shouldWithdraw = watched.asked
                watched.asked = false
                self.watchedRecording = watched
                if shouldWithdraw { self.onStillRecordingNudgeWithdrawn?() }
                self.logEndWatchStatus("explicit-call-not-active", bundleIdentifier: watched.bundleIdentifier)
                return
            }
            if let ended = record.explicitCallEndedAt { moments.append(ended.addingTimeInterval(Self.browserPostCallGraceSeconds)) }
            if record.tier == .browserTier2 {
                // Keep the upstream audio fallback for browsers without a page identity.
                audioUnknown = watched.browserMicUnknown
                if !watched.needsBrowserEndProof, let releasedAt = watched.browserMicReleasedAt {
                    moments.append(releasedAt.addingTimeInterval(Self.endSignalGraceSeconds))
                }
                if let endedAt = watched.browserCallEndedAt {
                    moments.append(endedAt.addingTimeInterval(Self.browserPostCallGraceSeconds))
                }
            } else {
                audioUnknown = self.audioQueryUnknown || self.ambiguousOwners.contains(watched.pid)
                // A meeting window can disappear while the call is still active (for example,
                // when it is minimized). Only consider that loss after observing app audio stop.
                if record.processAudioObserved, !record.processAudioWasActive, !self.audioQueryUnknown,
                   record.windowEvidenceAt == nil, let windowLostAt = record.windowLostAt
                {
                    moments.append(windowLostAt.addingTimeInterval(Self.micReleaseEpisodeEndSeconds))
                }
                // An unknown audio query is not a release, and an app whose audio we never saw running
                // gives no release to read. Teams and Webex keep a window open all day, so for them
                // this is the only sign the call is over.
                if watched.sawProcessAudio, !self.audioQueryUnknown, let inactiveAt = record.processAudioInactiveAt {
                    moments.append(inactiveAt.addingTimeInterval(Self.endSignalGraceSeconds))
                }
            }
            askAt = moments.min()
        } else {
            let goneAt = watched.appGoneAt ?? now
            watched.appGoneAt = goneAt
            askAt = goneAt.addingTimeInterval(Self.endSignalGraceSeconds)
        }
        // Speech can explain an ambiguous disconnect. A positive post-call page is already an
        // explicit end; its question still leaves capture running until the user chooses Stop.
        let hasExplicitBrowserEnd = (watched.tier == .browserTier2 && watched.browserCallEndedAt != nil)
            || self.records[watched.pid]?.explicitCallEndedAt != nil
        let stillTalking = !hasExplicitBrowserEnd && self.lastSpeechAt().map { now.timeIntervalSince($0) < Self.speechQuietSeconds } == true
        let evidenceUncertain = audioUnknown && !hasExplicitBrowserEnd && watched.appGoneAt == nil
        let shouldAsk = askAt.map { now.timeIntervalSinceReferenceDate >= $0.timeIntervalSinceReferenceDate } == true
            && !stillTalking && !evidenceUncertain && !watched.asked
        // An automatic stop requires continued evidence. Resume, fresh speech, or an unreadable
        // query cancels it; valid end evidence can offer a new full countdown later.
        let shouldWithdraw = watched.asked && (askAt == nil || stillTalking || evidenceUncertain)
        if shouldAsk { watched.asked = true }
        if shouldWithdraw { watched.asked = false }
        self.watchedRecording = watched
        let status: String
        if watched.asked {
            status = "question-requested"
        } else if askAt != nil {
            status = stillTalking ? "waiting-for-caption-quiet" : "waiting-for-end-grace"
        } else if audioUnknown {
            status = "audio-query-unknown"
        } else {
            status = watched.sawProcessAudio ? "no-end-signal" : "waiting-for-app-audio"
        }
        self.logEndWatchStatus(status, bundleIdentifier: watched.bundleIdentifier)
        if shouldAsk {
            DebugLogger.shared.log("end-of-meeting-asked", source: "MeetingAutoDetector")
            self.onStillRecordingNudge?()
        } else if shouldWithdraw {
            DebugLogger.shared.log("end-of-meeting-withdrawn", source: "MeetingAutoDetector")
            self.onStillRecordingNudgeWithdrawn?()
        }
    }

    // MARK: - Disarm on lock / sleep / fast-user-switch — mic bits are unreliable across these.

    func disarmAndClearTransientState() {
        self.disarmed = true
        self.stopInputListener()
        self.audioQueryUnknown = false
        let unconsumedIDs = self.episodesByKey.values.compactMap { episode in
            episode.consumed ? nil : episode.id
        }
        for (pid, record) in self.records {
            if let at = record.lastFrontmostAt { self.frontmostBeforeDisarm[pid] = (record.bundleIdentifier, at) }
        }
        self.records = [:]
        self.lastLoggedRejectionByPID.removeAll()
        self.titleEnrichmentInFlight.removeAll()
        self.titleEnrichmentGeneration.removeAll()
        self.lastMicReleaseAt = nil
        self.episodesByKey = [:]
        self.activeConsumedEpisodeKey = nil
        // With the records gone the app would look like it quit. Stop watching instead of guessing.
        // A pending automatic stop must not survive a lock, sleep, or user switch.
        self.recordingStopped(reason: "lock-sleep-or-session-switch")
        self.lastBrowserPollAt = [:]
        for episodeID in unconsumedIDs {
            self.onEpisodeInvalidated?(episodeID)
        }
    }

    /// Wake, unlock or a return to this user session. The disarm forgot every running app and no
    /// launch or activation event follows, so arm them again the way `start()` does, give back
    /// when each app was last in front and treat the app in front as activated: a call it is
    /// already in can then be detected.
    func rearmAfterTransientDisarm(screenJustUnlocked: Bool = false) {
        guard self.pollTask != nil || self.externallyDriven else { return }
        // A display also wakes on the lock screen and in a session switched away from. The
        // unlock or the return to this session re-arms instead.
        guard Self.sessionIsInteractive(self.sessionInfo(), screenJustUnlocked: screenJustUnlocked) else {
            DebugLogger.shared.log("rearm-deferred session-not-interactive", source: "MeetingAutoDetector")
            return
        }
        self.disarmed = false
        self.reconcileInputListener()
        self.workspaceEvents.start(isRegistryApp: { MeetingAppRegistry.tier(forBundleIdentifier: $0) != nil }) { [weak self] backfill in
            self?.handleBackfill(backfill)
        }
        // The process-audio path asks only whether the app was ever in front: a call app left in
        // the background keeps its attribution. The device path still needs a fresh activation.
        for (pid, front) in self.frontmostBeforeDisarm
            where self.records[pid]?.bundleIdentifier == front.bundleIdentifier && self.records[pid]?.lastFrontmostAt == nil
        {
            self.records[pid]?.lastFrontmostAt = front.at
        }
        self.frontmostBeforeDisarm = [:]
        if let pid = self.workspaceEvents.frontmostProcessID, let record = self.records[pid] {
            self.handleWorkspaceEvent(.init(kind: .activated, bundleIdentifier: record.bundleIdentifier, processID: pid), at: self.clock.now())
        }
        self.onRearmed?()
    }

    /// CGSession keys: the screen is not locked and this session owns the console. The unlock
    /// notification itself says the screen is unlocked, even if the key has not caught up yet.
    nonisolated static func sessionIsInteractive(_ info: [String: Any], screenJustUnlocked: Bool) -> Bool {
        guard (info["kCGSSessionOnConsoleKey"] as? Bool) != false else { return false }
        return screenJustUnlocked || (info["CGSSessionScreenIsLocked"] as? Bool) != true
    }

    private var transientDisarmObservers: [NSObjectProtocol] = []

    private func installTransientDisarmObservers() {
        let center = NSWorkspace.shared.notificationCenter
        self.transientDisarmObservers = [
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.disarmAndClearTransientState() }
            },
            center.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.disarmAndClearTransientState() }
            },
            center.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.disarmAndClearTransientState() }
            },
        ]
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            self.transientDisarmObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.rearmAfterTransientDisarm() }
            })
        }
        self.transientDisarmObservers.append(
            DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
            ) { [weak self] _ in MainActor.assumeIsolated { self?.disarmAndClearTransientState() } }
        )
        self.transientDisarmObservers.append(
            DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main
            ) { [weak self] _ in MainActor.assumeIsolated { self?.rearmAfterTransientDisarm(screenJustUnlocked: true) } }
        )
    }

    private func removeTransientDisarmObservers() {
        let center = NSWorkspace.shared.notificationCenter
        for observer in self.transientDisarmObservers {
            center.removeObserver(observer)
            DistributedNotificationCenter.default().removeObserver(observer)
        }
        self.transientDisarmObservers = []
    }
}
