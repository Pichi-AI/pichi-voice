#if os(macOS)
import Foundation
import PichiCallObservation

/// Generic module driver. The common scheduler owns its lifetime and cadence. A session pins
/// one module, process, window and document; absent/ambiguous evidence never changes its latch.
final nonisolated class MeetingModuleMicrophoneObserver: MeetingMicrophoneObservationPolling, @unchecked Sendable {
    private let selection: MeetingApplicationIdentity?
    private let runningOwners: @Sendable () -> [MeetingProcessOwner]
    private var application: MeetingApplicationIdentity?
    private let modules: MeetingCommunicationModuleSnapshot
    private let probe: any MeetingCommunicationObservationReading
    private let handler: MeetingMicrophoneMuteMonitor.Handler
    private let onStatus: MeetingMicrophoneMuteMonitor.StatusHandler
    private var reportedMute = false
    private let queue = DispatchQueue(label: "meeting.communication.microphone", qos: .utility)
    private var running = false
    private var stopped = false
    private var generation: UInt64 = 0
    private var pending = false
    private var windowID: UInt32?
    private var document: String?
    private var documentVersion: MeetingAXDocumentVersion?
    private var nextDiscovery = -Double.infinity
    private var moduleID: String?
    private var ownedChord: CommunicationPushToTalkChord?
    private var lastPublished: MeetingMicrophoneMuteState?
    private var transition = MeetingMuteTransitionState()
    private var rendered: (any MeetingMicrophoneObservationPolling)?
    private let logger: @Sendable (String) -> Void
    private var pollRounds = 0
    private var oneCallRounds = 0
    private var severalCallsRounds = 0
    private var probeFailures = 0
    private var lastLoggedMicrophone: String?
    private var microphoneLines = 0
    private let speakers: (any MeetingCallSpeakerObserving)?
    private var speakerApplication: MeetingApplicationIdentity?

    init(application: MeetingApplicationIdentity?, snapshot: MeetingCommunicationModuleSnapshot,
         probe: any MeetingCommunicationObservationReading = MeetingCommunicationAXProbe.shared,
         runningOwners: @escaping @Sendable () -> [MeetingProcessOwner] = CoreAudioProcessActivityProvider.runningOwners,
         logger: @escaping @Sendable (String) -> Void = { DebugLogger.shared.info($0, source: "MeetingModuleMicrophoneObserver") },
         speakers: (any MeetingCallSpeakerObserving)? = nil,
         onStatus: @escaping MeetingMicrophoneMuteMonitor.StatusHandler = { _ in },
         handler: @escaping MeetingMicrophoneMuteMonitor.Handler) {
        self.selection = application
        self.runningOwners = runningOwners
        self.logger = logger
        self.speakers = speakers
        self.onStatus = onStatus
        if application?.processID != nil, application?.capturesAllInstances != true { self.application = application }
        self.modules = snapshot; self.probe = probe; self.handler = handler
    }

    func start() {
        self.queue.async {
            guard !self.running, !self.stopped else { return }
            self.running = true; self.generation &+= 1
            self.publish(.unmuted, at: mach_absolute_time())
        }
    }

    func requestPoll() {
        self.queue.async {
            guard self.running else { return }
            if let rendered = self.rendered { rendered.requestPoll(); return }
            if self.transition.temporaryUnmute, let application = self.application, let window = self.windowID,
               !self.probe.ownsFocus(application: application, windowID: window, boundDocument: self.document, documentVersion: self.documentVersion) {
                self.ownedChord = nil
                let now = mach_absolute_time()
                if self.transition.retireTemporaryGrant(at: now) { self.publish(.muted, at: now, unsafeStart: now, refine: true) }
            }
            guard !self.pending else { return }
            let candidates: [MeetingApplicationIdentity]
            if let application = self.application { candidates = [application] }
            else {
                let now = ProcessInfo.processInfo.systemUptime
                guard now >= self.nextDiscovery else { return }
                self.nextDiscovery = now + 1
                candidates = self.runningOwners().compactMap { owner in
                    guard self.selection == nil || self.selection?.bundleIdentifier == owner.bundleIdentifier,
                          !self.modules.registry.candidates(bundleIdentifier: owner.bundleIdentifier).isEmpty else { return nil }
                    return MeetingApplicationIdentity(bundleIdentifier: owner.bundleIdentifier, processID: owner.processID, displayName: owner.bundleIdentifier)
                }
            }
            guard !candidates.isEmpty, candidates.count <= 16 else { return }
            self.speakerApplication = candidates.count == 1 ? candidates[0] : nil
            self.pending = true
            self.poll(candidates[...], positives: [], generation: self.generation)
        }
    }

    private func poll(_ remaining: ArraySlice<MeetingApplicationIdentity>, positives: [MeetingCommunicationObservation], generation: UInt64) {
        guard let target = remaining.first else {
            self.pending = false
            self.consume(positives)
            return
        }
        self.probe.request(application: target, boundWindowID: self.windowID, boundDocument: self.document,
                           allowFocusedBrowserWindow: self.selection != nil || self.windowID != nil, modules: self.modules) { [weak self] rows in
            self?.queue.async { [weak self] in
                guard let self, self.running, generation == self.generation else { return }
                if let application = self.speakerApplication {
                    self.speakerApplication = nil
                    self.speakers?.request(.init(application: application, document: self.document, modules: self.modules))
                }
                guard let rows else { self.probeFailures += 1; self.pending = false; return }
                let valid = rows.filter { row in
                    row.snapshot.processID == target.processID && row.snapshot.bundleIdentifier == target.bundleIdentifier
                        && row.evidence.callState != .indeterminate
                }
                self.poll(remaining.dropFirst(), positives: positives + valid, generation: generation)
            }
        }
    }

    private func consume(_ allPositive: [MeetingCommunicationObservation]) {
        let connected = allPositive.filter { $0.evidence.callState == .inCall || $0.evidence.callState == .onHold }
        // Until an all-audio source is bound, ringing in another application is unrelated.
        let positive = self.windowID == nil && (self.application == nil || !connected.isEmpty) ? connected : allPositive
        self.pollRounds += 1
        if positive.count == 1 { self.oneCallRounds += 1 } else if positive.count > 1 { self.severalCallsRounds += 1 }
        guard positive.count == 1, let observation = positive.first,
              MeetingMicrophoneMuteMonitor.elapsed(since: observation.acquiredAtHostTime, until: mach_absolute_time()) <= 0.65 else { return }
        if self.moduleID != nil {
            guard self.moduleID == observation.evidence.moduleID, self.windowID == observation.snapshot.windowID,
                  self.document == observation.snapshot.documentURL, self.documentVersion == observation.documentVersion else { return }
        } else if observation.evidence.callState == .inCall || observation.evidence.callState == .onHold {
            let source = observation.snapshot
            let bound = MeetingApplicationIdentity(bundleIdentifier: source.bundleIdentifier, processID: source.processID,
                                                  displayName: source.bundleIdentifier, windowID: source.windowID)
            self.application = bound
            self.moduleID = observation.evidence.moduleID
            self.windowID = source.windowID
            self.document = source.documentURL
            self.documentVersion = observation.documentVersion
            self.onStatus(.bound)
            if let registration = self.modules.registration(id: observation.evidence.moduleID),
               registration.renderedBundleIdentifiers.contains(bound.bundleIdentifier), let factory = registration.renderedFactory {
                let binding = MeetingRenderedMicrophoneBinding(observation: observation, previous: self.transition.state)
                self.reportMuteIfShown(observation.evidence)
                let rendered = factory(bound, binding, self.onStatus, self.handler)
                self.rendered = rendered
                self.logger("Meeting mute_observation bound module=\(observation.evidence.moduleID) method=rendered")
                rendered.start()
                return
            }
            self.logger("Meeting mute_observation bound module=\(observation.evidence.moduleID) method=accessibility")
        }
        self.reportMuteIfShown(observation.evidence)
        let state: MeetingMicrophoneMuteState?
        switch observation.evidence.callState {
        case .ringing, .onHold, .ended: state = .muted
        case .inCall:
            switch observation.evidence.microphoneState {
            case .muted: state = .muted
            case .unmuted: state = .unmuted
            case .indeterminate: state = nil
            }
        case .prejoin, .indeterminate: state = nil
        }
        let microphone = state.map { $0 == .muted ? "muted" : "unmuted" } ?? "unknown"
        if microphone != self.lastLoggedMicrophone, self.microphoneLines < 200 {
            self.lastLoggedMicrophone = microphone
            self.microphoneLines += 1
            self.logger("Meeting mute_observation microphone=\(microphone)")
        }
        if self.transition.observe(state, at: observation.acquiredAtHostTime) {
            self.publish(self.transition.state, at: observation.acquiredAtHostTime)
        }
    }

    private func reportMuteIfShown(_ evidence: CommunicationModuleEvidence) {
        guard evidence.callState == .inCall, evidence.microphoneState == .muted, !self.reportedMute else { return }
        self.reportedMute = true
        self.onStatus(.microphoneMuted)
    }

    func handleSharedPTT(_ event: MeetingMutePTTListener.Event) {
        self.queue.async {
            guard self.running else { return }
            if let rendered = self.rendered { rendered.handleSharedPTT(event); return }
            let now = mach_absolute_time()
            switch event {
            case .disabled:
                self.ownedChord = nil
                if self.transition.retireTemporaryGrant(at: now) { self.publish(.muted, at: now, unsafeStart: now, refine: true) }
            case let .modifiersChanged(timestamp, flags):
                guard let owned = self.ownedChord, !MeetingPTTChordMatcher.modifiersMatch(owned, flags: flags) else { return }
                self.ownedChord = nil
                self.releasePTT(timestamp: timestamp, processedAt: now)
            case let .key(held, timestamp, code, flags):
                guard let moduleID = self.moduleID, let chords = self.modules.registration(id: moduleID)?.module.descriptor.pushToTalkChords else { return }
                if held {
                    guard let chord = MeetingPTTChordMatcher.chord(in: chords, keyCode: code, flags: flags) else { return }
                    guard let application = self.application, let window = self.windowID,
                          self.probe.ownsFocus(application: application, windowID: window, boundDocument: self.document, documentVersion: self.documentVersion) else { return }
                    self.ownedChord = chord
                    self.transition.keyDown(at: timestamp.map(MeetingMicrophoneMuteMonitor.hostTime(nanoseconds:)))
                } else {
                    guard self.ownedChord?.keyCode == code else { return }
                    self.ownedChord = nil
                    self.releasePTT(timestamp: timestamp, processedAt: now)
                }
            }
        }
    }

    private func releasePTT(timestamp: UInt64?, processedAt now: UInt64) {
        guard let observation = self.transition.releaseObservation(
            eventTime: timestamp.map(MeetingMicrophoneMuteMonitor.hostTime(nanoseconds:)),
            processedAt: now, generation: self.generation) else { return }
        self.publish(observation.state, at: observation.observedAtHostTime,
                     unsafeStart: observation.unsafeStartHostTime,
                     until: observation.refinementUntilHostTime, refine: true)
    }

    func stop() async {
        let rendered: (any MeetingMicrophoneObservationPolling)? = await withCheckedContinuation { continuation in
            self.queue.async {
                if self.running {
                    self.logger("Meeting mute_observation summary bound=\(self.moduleID != nil) module=\(self.moduleID ?? "none") " +
                        "polls=\(self.pollRounds) oneCall=\(self.oneCallRounds) severalCalls=\(self.severalCallsRounds) probeFailures=\(self.probeFailures)")
                }
                self.speakers?.stop()
                self.running = false; self.stopped = true; self.generation &+= 1
                let rendered = self.rendered; self.rendered = nil
                continuation.resume(returning: rendered)
            }
        }
        await rendered?.stop()
    }

    private func publish(_ state: MeetingMicrophoneMuteState, at observed: UInt64,
                         unsafeStart: UInt64? = nil, until: UInt64? = nil, refine: Bool = false) {
        guard self.running, state != self.lastPublished || refine else { return }
        self.lastPublished = state
        let now = mach_absolute_time()
        self.handler(.init(state: state, observedAtHostTime: state == .muted ? now : observed,
            generation: self.generation, unsafeStartHostTime: unsafeStart ?? (state == .muted ? observed : nil), refinementUntilHostTime: until))
        if state == .muted { self.transition.negativeWasProcessed(at: mach_absolute_time()) }
    }
}
#endif
