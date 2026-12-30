#if os(macOS)
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import PichiCallObservation
@preconcurrency import ScreenCaptureKit

nonisolated struct MeetingMicrophoneMuteObservation: Sendable {
    let state: MeetingMicrophoneMuteState
    /// Raw mach_absolute_time units. A visual transition starts before AX and native capture.
    let observedAtHostTime: UInt64
    let generation: UInt64
    /// A passive key event can arrive after a newer frame. Its acquisition boundary must
    /// narrow earlier approvals independently of observation freshness. Zero revokes all.
    var unsafeStartHostTime: UInt64? = nil
    /// Historical PTT refinement ends at the first rendered unmute following that release,
    /// so later legitimate closed epochs are not clipped by an old keyboard event.
    var refinementUntilHostTime: UInt64? = nil
}

/// Only scalar ownership and mute history cross from discovery to the rendered reader.
nonisolated struct MeetingRenderedMicrophoneBinding: Sendable {
    let windowID: UInt32
    let document: String?
    let acquiredAt: UInt64
    let initiallyMuted: Bool
    let hasMicrophoneReading: Bool

    init(observation: MeetingCommunicationObservation, previous: MeetingMicrophoneMuteState) {
        self.windowID = observation.snapshot.windowID
        self.document = observation.snapshot.documentURL
        self.acquiredAt = observation.acquiredAtHostTime
        self.hasMicrophoneReading = !observation.muteOnly && observation.evidence.callState == .inCall &&
            observation.evidence.microphoneState != .indeterminate
        self.initiallyMuted = previous == .muted || observation.evidence.callState == .onHold || observation.evidence.microphoneState == .muted
    }
}

nonisolated enum MeetingCallObservationStatus: Sendable {
    case bound
    case microphoneMuted
    case synchronizationChanged(Bool)
}

/// Presentation only. The observer's existing tick ages a reading even if an AX
/// request stalls. Neither the initial recording state nor a window ID is a reading.
nonisolated struct MeetingCallMicrophoneConfirmation {
    private var lastReading: UInt64?

    mutating func confirm(at time: UInt64, report: MeetingMicrophoneMuteMonitor.StatusHandler) {
        let first = self.lastReading == nil
        self.lastReading = max(self.lastReading ?? time, time)
        if first { report(.synchronizationChanged(true)) }
    }

    mutating func expire(at now: UInt64, report: MeetingMicrophoneMuteMonitor.StatusHandler) {
        guard let lastReading, now >= lastReading,
              MeetingMicrophoneMuteMonitor.elapsed(since: lastReading, until: now) >= MeetingBrowserSignals.lifetime else { return }
        self.clear(report: report)
    }

    mutating func clear(report: MeetingMicrophoneMuteMonitor.StatusHandler) {
        guard self.lastReading != nil else { return }
        self.lastReading = nil
        report(.synchronizationChanged(false))
    }
}

/// Best-effort observation of the selected conference's actual microphone control. It never
/// opens an audio device, requests a permission or persists an image. Missing observations
/// preserve the last state; a new attempt starts unmuted by the recording policy.
/// The capture owner must apply its bounded quarantine before every microphone PCM sink.
final nonisolated class MeetingMicrophoneMuteMonitor: @unchecked Sendable {
    typealias Handler = @Sendable (MeetingMicrophoneMuteObservation) -> Void
    typealias StatusHandler = @Sendable (MeetingCallObservationStatus) -> Void
    private static let nativeRequests = NativeRequestLease()
    private static let nativeTimeoutSeconds = 3.0
    private static let maximumSnapshotAge = 0.65

    private let application: MeetingApplicationIdentity?
    private let handler: Handler
    private let onStatus: StatusHandler
    private var reportedBinding: Bool
    private var reportedMute = false
    private var confirmation = MeetingCallMicrophoneConfirmation()
    private let queue = DispatchQueue(label: "meeting.microphone-mute.monitor", qos: .utility)
    private let locator = MeetingMuteControlLocator()
    private var generation: UInt64 = 0
    private var running = false
    private var started = false
    private var stopped = false
    private var pending: PendingRequest?
    private var content: SCShareableContent?
    private var lastMetadataAttempt = -Double.infinity
    private var lastUnboundGeometryRefresh = -Double.infinity
    private var unboundGeometry: [UInt32: (frame: CGRect, title: String?)] = [:]
    private var boundWindowID: UInt32?
    private var boundDocumentURL: String?
    private let binding: MeetingRenderedMicrophoneBinding?
    private var transition = MeetingMuteTransitionState()
    private var lastPublishedState: MeetingMicrophoneMuteState?
    private let renderedStatus: (any MeetingRenderedAudioStatusObserving)?
    private let platform: MeetingMuteControlLocator.Platform?
    private let pushToTalkChords: [CommunicationPushToTalkChord]
    private var ownedChord: CommunicationPushToTalkChord?

    private struct PendingRequest {
        let id: UUID
        let generation: UInt64
    }

    /// SCScreenshotManager and SCShareableContent expose no cancellation API. Keep at most one
    /// native request across monitor instances, including a retired generation awaiting reply.
    /// Stopping joins observation delivery, not an undocumented native cancellation operation.
    final class NativeRequestLease: @unchecked Sendable {
        private let lock = NSLock()
        private var owner: UUID?
        func acquire() -> UUID? {
            self.lock.lock(); defer { self.lock.unlock() }
            guard self.owner == nil else { return nil }
            let id = UUID(); self.owner = id; return id
        }
        func release(_ id: UUID) {
            self.lock.lock(); defer { self.lock.unlock() }
            if self.owner == id { self.owner = nil }
        }
    }

    init(application: MeetingApplicationIdentity?, controlPlatform: MeetingMuteControlLocator.Platform? = nil,
         renderedStatus: (any MeetingRenderedAudioStatusObserving)? = nil,
         pushToTalkChords: [CommunicationPushToTalkChord] = [.init()], binding: MeetingRenderedMicrophoneBinding? = nil,
         onStatus: @escaping StatusHandler = { _ in }, handler: @escaping Handler) {
        self.application = application
        self.handler = handler
        self.onStatus = onStatus
        self.reportedBinding = binding != nil
        self.binding = binding
        self.boundWindowID = binding?.windowID
        self.boundDocumentURL = binding?.document.flatMap(MeetingMuteControlLocator.meetDocumentIdentity)
        self.platform = controlPlatform
        self.renderedStatus = renderedStatus
        self.pushToTalkChords = pushToTalkChords
    }

    func start() {
        self.queue.async { [weak self] in
            guard let self, !self.started, !self.stopped else { return }
            self.started = true
            self.running = true
            DebugLogger.shared.info("Meeting mute observer started: accessibilityTrusted=\(AXIsProcessTrusted())", source: "MeetingMicrophoneMuteMonitor")
            self.generation &+= 1
            if let binding = self.binding {
                if binding.initiallyMuted {
                    _ = self.transition.observe(.muted, at: binding.acquiredAt)
                    self.publishTransition(at: binding.acquiredAt)
                }
                if binding.hasMicrophoneReading {
                    self.confirmation.confirm(at: binding.acquiredAt, report: self.onStatus)
                }
            } else {
                self.publish(.unmuted, at: mach_absolute_time())
            }
        }
    }

    func requestPoll() { self.queue.async { [weak self] in self?.poll() } }

    func handleSharedPTT(_ event: MeetingMutePTTListener.Event) {
        self.queue.async { [weak self] in self?.handlePTT(event) }
    }

    /// After this returns, no observation callback from this monitor can execute. A late SDK
    /// completion can only release its static native-request lease and discard its result.
    func stop() async {
        await withCheckedContinuation { continuation in
            self.queue.async {
                guard !self.stopped else { continuation.resume(); return }
                self.stopped = true
                self.running = false
                self.generation &+= 1
                self.pending = nil
                self.content = nil
                self.unboundGeometry.removeAll()
                self.locator.invalidate()
                self.renderedStatus?.invalidate()
                continuation.resume()
            }
        }
    }

    private func poll() {
        guard self.running else { return }
        self.confirmation.expire(at: mach_absolute_time(), report: self.onStatus)
        guard self.platform != nil, AXIsProcessTrusted() else { return }
        let began = mach_absolute_time()
        if self.transition.temporaryUnmute, let pid = self.application?.processID,
           (NSWorkspace.shared.frontmostApplication?.processIdentifier != pid
                || !(self.renderedStatus?.ownsFocusedWindow(processID: pid) == true || self.locator.ownsFocusedWindow(processID: pid))) {
            self.ownedChord = nil
            if self.transition.retireTemporaryGrant(at: began) { self.publish(.muted, at: began, unsafeStart: began, refineBoundary: true) }
        }
        if let renderedStatus = self.renderedStatus, let pid = self.application?.processID {
            let snapshot = renderedStatus.sample(processID: pid, boundWindowID: self.boundWindowID)
            if let windowID = snapshot.callWindowID {
                if snapshot.state != nil || snapshot.temporaryHUDVisible == true { self.bind(windowID: windowID) }
                self.reportMuteIfShown(snapshot.state)
                var changed = self.transition.observe(snapshot.state, at: began)
                changed = self.transition.observeTemporaryHUD(snapshot.temporaryHUDVisible, at: began,
                    corroboratedUnmute: snapshot.state == .unmuted) || changed
                if changed { self.publishTransition(at: began) }
                // The local tile supplies an explicit rendered state without capturing an icon.
                if snapshot.state != nil || snapshot.temporaryHUDVisible == true {
                    self.confirmation.confirm(at: began, report: self.onStatus)
                    return
                }
            }
        }
        guard self.pending == nil else { return }
        guard CGPreflightScreenCaptureAccess() else { return }
        guard self.content != nil else { self.requestMetadata(at: began); return }
        guard let control = self.resolveControl() else { return }
        self.requestImage(control, began: began)
    }

    private func requestMetadata(at began: UInt64) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - self.lastMetadataAttempt >= 1 else { return }
        self.lastMetadataAttempt = now
        guard let id = Self.nativeRequests.acquire() else {
            return
        }
        let request = PendingRequest(id: id, generation: self.generation)
        self.pending = request
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { [weak self] content, _ in
            Self.nativeRequests.release(id)
            self?.queue.async { [weak self] in
                guard let self, self.running, self.generation == request.generation, self.pending?.id == id else { return }
                self.pending = nil
                guard Self.elapsed(since: began, until: mach_absolute_time()) <= Self.nativeTimeoutSeconds,
                      let content else { return }
                self.content = content
            }
        }
    }

    private func resolveControl() -> MeetingMuteControlLocator.LocatedControl? {
        guard let content = self.content, let platform = self.platform,
              let application = self.application, let pid = application.processID else { return nil }
        let selectedID = self.boundWindowID ?? application.windowID
        var currentFrame: CGRect?
        var currentTitle: String?
        if let id = selectedID,
           let record = (CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]])?.first,
           (record[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
           let bounds = record[kCGWindowBounds as String] as? [String: Any] {
            currentFrame = CGRect(dictionaryRepresentation: bounds as CFDictionary)
            currentTitle = record[kCGWindowName as String] as? String
        } else if selectedID == nil {
            self.refreshUnboundGeometryIfNeeded(processID: pid)
        }
        let windows = content.windows.compactMap { window -> MeetingMuteControlLocator.WindowDescriptor? in
            guard let owner = window.owningApplication, owner.processID == pid,
                  owner.bundleIdentifier == application.bundleIdentifier,
                  selectedID == nil || window.windowID == selectedID else { return nil }
            let geometry: (frame: CGRect, title: String?)
            if selectedID != nil {
                guard let currentFrame else { return nil }
                geometry = (currentFrame, currentTitle ?? window.title)
            } else {
                // A stale SCK rectangle must not prevent first binding after a move or resize.
                // Missing current geometry supplies no transition until the next bounded refresh.
                guard let current = self.unboundGeometry[window.windowID] else { return nil }
                geometry = current
            }
            return .init(windowID: window.windowID, processID: pid, bundleIdentifier: owner.bundleIdentifier,
                frame: geometry.frame, title: geometry.title ?? window.title)
        }
        guard let control = self.locator.resolve(platform: platform, windows: windows) else { return nil }
        if self.boundWindowID != nil, control.documentURL != self.boundDocumentURL { return nil }
        self.bind(windowID: control.windowID)
        self.boundDocumentURL = control.documentURL
        return control
    }

    private func reportMuteIfShown(_ state: MeetingMicrophoneMuteState?) {
        guard state == .muted, !self.reportedMute else { return }
        self.reportedMute = true
        self.onStatus(.microphoneMuted)
    }

    private func bind(windowID: UInt32) {
        self.boundWindowID = windowID
        guard !self.reportedBinding else { return }
        self.reportedBinding = true
        self.onStatus(.bound)
    }

    private func refreshUnboundGeometryIfNeeded(processID: Int32) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - self.lastUnboundGeometryRefresh >= 1 else { return }
        self.lastUnboundGeometryRefresh = now
        self.unboundGeometry.removeAll(keepingCapacity: true)
        let allowedIDs = Set(self.content?.windows.compactMap { window -> UInt32? in
            guard let owner = window.owningApplication, owner.processID == processID,
                  owner.bundleIdentifier == self.application?.bundleIdentifier else { return nil }
            return window.windowID
        } ?? [])
        guard !allowedIDs.isEmpty, allowedIDs.count <= 64 else { return }
        guard let records = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
              records.count <= 4_096 else { return }
        for record in records {
            guard (record[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == processID,
                  let id = (record[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  allowedIDs.contains(id),
                  let bounds = record[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { continue }
            self.unboundGeometry[id] = (frame, record[kCGWindowName as String] as? String)
        }
    }

    private func requestImage(_ control: MeetingMuteControlLocator.LocatedControl, began: UInt64) {
        guard let content = self.content,
              let window = content.windows.first(where: { $0.windowID == control.windowID }),
              let display = content.displays.first(where: { $0.frame.contains(control.iconFrame) }) else {
            return
        }
        guard let id = Self.nativeRequests.acquire() else {
            return
        }
        let request = PendingRequest(id: id, generation: self.generation)
        self.pending = request
        let filter = SCContentFilter(display: display, including: [window])
        let configuration = SCStreamConfiguration()
        configuration.sourceRect = control.iconFrame.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        configuration.width = 48
        configuration.height = 48
        configuration.showsCursor = false
        configuration.capturesAudio = false
        if #available(macOS 15.0, *) { configuration.captureMicrophone = false }
        SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) { [weak self] image, _ in
            Self.nativeRequests.release(id)
            self?.queue.async { [weak self] in
                guard let self, self.running, self.generation == request.generation, self.pending?.id == id else { return }
                self.pending = nil
                guard Self.elapsed(since: began, until: mach_absolute_time()) <= Self.maximumSnapshotAge,
                      let image, let fresh = self.resolveControl(),
                      fresh.windowID == control.windowID, fresh.geometryRevision == control.geometryRevision,
                      let sample = MeetingMuteIconProof.sample(image) else {
                    return
                }
                let visual = MeetingMuteIconProof.classify(rgb: sample)
                let state = MeetingMuteObservationPolicy.state(before: control.semanticState, after: fresh.semanticState, visual: visual)
                self.reportMuteIfShown(state)
                if self.transition.observe(state, at: began) { self.publishTransition(at: began) }
                if state != nil { self.confirmation.confirm(at: began, report: self.onStatus) }
            }
        }
    }

    private func publishTransition(at snapshotStart: UInt64) {
        let muted = self.transition.state == .muted
        let processedAt = mach_absolute_time()
        self.publish(self.transition.state, at: muted ? processedAt : snapshotStart,
            unsafeStart: muted ? snapshotStart : nil)
    }

    private func publish(_ state: MeetingMicrophoneMuteState, at time: UInt64,
        unsafeStart: UInt64? = nil, refinementUntil: UInt64? = nil, refineBoundary: Bool = false) {
        guard self.running,
              self.lastPublishedState != state || refineBoundary else { return }
        self.lastPublishedState = state
        self.handler(MeetingMicrophoneMuteObservation(state: state, observedAtHostTime: time,
            generation: self.generation, unsafeStartHostTime: unsafeStart, refinementUntilHostTime: refinementUntil))
        // The synchronous capture handler installs its negative fence before returning.
        if state == .muted { self.transition.negativeWasProcessed(at: mach_absolute_time()) }
    }

    private func handlePTT(_ event: MeetingMutePTTListener.Event) {
        guard self.running else { return }
        let now = mach_absolute_time()
        switch event {
        case .disabled:
            self.ownedChord = nil
            if self.transition.retireTemporaryGrant(at: now) { self.publish(.muted, at: now, unsafeStart: now, refineBoundary: true) }
        case let .modifiersChanged(timestamp, flags):
            guard let owned = self.ownedChord, !MeetingPTTChordMatcher.modifiersMatch(owned, flags: flags) else { return }
            self.ownedChord = nil
            self.releasePTT(timestamp: timestamp, processedAt: now)
        case let .key(held, timestamp, code, flags):
            if held {
                guard let chord = MeetingPTTChordMatcher.chord(in: self.pushToTalkChords, keyCode: code, flags: flags) else { return }
                guard let pid = self.application?.processID,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                      self.renderedStatus?.ownsFocusedWindow(processID: pid) == true || self.locator.ownsFocusedWindow(processID: pid) else { return }
                self.ownedChord = chord
                self.transition.keyDown(at: timestamp.map(Self.hostTime(nanoseconds:)))
            } else {
                guard self.ownedChord?.keyCode == code else { return }
                self.ownedChord = nil
                self.releasePTT(timestamp: timestamp, processedAt: now)
            }
        }
    }

    private func releasePTT(timestamp: UInt64?, processedAt now: UInt64) {
        guard let observation = self.transition.releaseObservation(
            eventTime: timestamp.map(Self.hostTime(nanoseconds:)), processedAt: now,
            generation: self.generation) else { return }
        self.publish(observation.state, at: observation.observedAtHostTime,
                     unsafeStart: observation.unsafeStartHostTime,
                     refinementUntil: observation.refinementUntilHostTime, refineBoundary: true)
    }

    static func hostTime(nanoseconds: UInt64) -> UInt64 {
        let divisor = UInt64(self.timebase.numer), multiplier = UInt64(self.timebase.denom)
        return (nanoseconds / divisor) * multiplier + (nanoseconds % divisor) * multiplier / divisor
    }

    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t(); mach_timebase_info(&info); return info
    }()

    static func elapsed(since start: UInt64, until end: UInt64) -> Double {
        guard end >= start else { return .infinity }
        return Double(end - start) * Double(self.timebase.numer) / Double(self.timebase.denom) / 1_000_000_000
    }
}

nonisolated enum MeetingMuteObservationPolicy {
    static func state(before: MeetingMuteSemanticState, after: MeetingMuteSemanticState,
        visual: MeetingMuteVisualState) -> MeetingMicrophoneMuteState? {
        if visual == .muted { return .muted }
        if before == .unmuted, after == .unmuted, visual == .unmuted { return .unmuted }
        return nil
    }
}
#endif
