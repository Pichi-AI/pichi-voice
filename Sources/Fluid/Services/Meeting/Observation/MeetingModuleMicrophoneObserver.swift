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
    private var microphoneConfirmation = MeetingCallMicrophoneConfirmation()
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
    private var pendingPage: MeetingBrowserMuteSample?
    private var unverifiedMute: MeetingBrowserMuteSample? {
        didSet {
            guard let page = self.unverifiedMute else { self.ownMuteSince = nil; return }
            guard oldValue?.samePage(as: page) != true else { return }
            // A duplicate mute cannot acquire ownership of a denial from the window.
            // A temporary PTT grant also has a muted base.
            self.ownMuteSince = self.transition.state == .unmuted && !self.transition.temporaryUnmute ? self.hostTime() : nil
            self.vetoHeard = page.receivedAt
        }
    }
    /// Only a page that closed an open microphone can restore it without a joint reading.
    private var ownMuteSince: UInt64?
    private var vetoHeard: UInt64 = 0
    private var boundPage: MeetingBrowserMuteSample?
    /// The only call page of the selected browser while no window confirms it. Its mute counts beside other tabs too.
    private var followedPage: MeetingBrowserMuteSample?
    /// A self-restored page still owes the next closing edge even if its controls disappear.
    /// Unlike a binding this gives the page no permission to open the microphone.
    private var restoredWithoutWindow = false
    /// A disagreeing window may close the gate, but cannot claim a different call.
    /// Until a page and a window agree, selecting a tab alone is insufficient.
    private var disputedWindowMute = false
    private var pageEnded: Bool { (self.boundPage ?? self.unverifiedMute)?.signal.phase == .ended }
    private var pageMuted = false
    private var pageConfirmedByWindow = false
    /// The call whose page was reloaded, rejoined or lost. Only a page of the same room, seen in a window
    /// reading taken after this moment, may continue it.
    private struct ReopenedCall {
        let at: UInt64
        let application: MeetingApplicationIdentity?
        let moduleID: String?
        let document: String?
    }
    private var reopened: ReopenedCall?
    /// A bound page that another one replaced. It was only hidden if it reports the call again.
    private var releasedPage: MeetingBrowserMuteSample?
    private var lastCompetingPage: UInt64?
    private let hostTime: @Sendable () -> UInt64
    private var ownedChord: CommunicationPushToTalkChord?
    private var lastPublished: MeetingMicrophoneMuteState?
    private var transition = MeetingMuteTransitionState()
    private var rendered: (any MeetingMicrophoneObservationPolling)?
    private let logger: @Sendable (String) -> Void
    private var pollRounds = 0
    private var oneCallRounds = 0
    private var severalCallsRounds = 0
    private var probeFailures = 0
    private let speakers: MeetingCallSpeakerMonitor?

    init(application: MeetingApplicationIdentity?, snapshot: MeetingCommunicationModuleSnapshot,
         probe: any MeetingCommunicationObservationReading = MeetingCommunicationAXProbe.shared,
         runningOwners: @escaping @Sendable () -> [MeetingProcessOwner] = CoreAudioProcessActivityProvider.runningOwners,
         logger: @escaping @Sendable (String) -> Void = { DebugLogger.shared.info($0, source: "MeetingModuleMicrophoneObserver") },
         speakers: MeetingCallSpeakerMonitor? = nil,
         hostTime: @escaping @Sendable () -> UInt64 = { mach_absolute_time() },
         onStatus: @escaping MeetingMicrophoneMuteMonitor.StatusHandler = { _ in },
         handler: @escaping MeetingMicrophoneMuteMonitor.Handler) {
        self.speakers = speakers
        self.hostTime = hostTime
        self.selection = application
        self.runningOwners = runningOwners
        self.logger = logger
        self.onStatus = onStatus
        if application?.processID != nil, application?.capturesAllInstances != true { self.application = application }
        self.modules = snapshot; self.probe = probe; self.handler = handler
    }

    func start() {
        self.queue.async {
            guard !self.running, !self.stopped else { return }
            self.running = true; self.generation &+= 1
            self.publish(.unmuted, at: self.hostTime())
        }
    }

    /// The capture engine calls start before creating the microphone runtime.
    /// A known initial mute must reach the gate before start returns.
    func start(browser: MeetingBrowserMuteSample?) {
        guard let browser else { self.start(); return }
        self.queue.sync {
            guard !self.running, !self.stopped else { return }
            self.running = true
            self.generation &+= 1
            self.consumePage(browser)
            if self.lastPublished == nil { self.publish(self.transition.state, at: self.hostTime()) }
        }
    }

    func receiveBrowser(_ sample: MeetingBrowserMuteSample) {
        self.queue.async { [weak self] in self?.consumePage(sample) }
    }

    /// AX can identify the selected tab once, then lose it when another tab
    /// is foregrounded. Never transfer that proof to another document or PID.
    private func consumePage(_ sample: MeetingBrowserMuteSample, confirmation: MeetingCommunicationObservation? = nil) {
        guard self.running, self.rendered == nil,
              self.selection == nil || self.selection?.bundleIdentifier == "com.google.Chrome",
              self.application?.processID == nil || self.application?.processID == sample.pid else { return }
        let signal = sample.signal
        let now = self.hostTime()
        // This runs again when AX confirms a pending page. A stale unmute
        // must not bind a document or supply proof for later native recovery.
        let staleUnmute = signal.mute == .unmuted && !sample.canUnmute(at: now)
        let age = MeetingMicrophoneMuteMonitor.elapsed(since: sample.sampledAt, until: now)
        self.releaseReopenedPage(for: sample)
        if let bound = self.boundPage {
            // A terminal observation from our bound document still retires
            // the session if the local delivery queue was delayed. It can
            // only remove an approval, never authorize a new one.
            guard age < MeetingBrowserSignals.lifetime || signal.phase == .ended else { return }
            guard bound.samePage(as: sample) else {
                if signal.phase == .connected, bound.activity == nil { self.lastCompetingPage = now }
                return
            }
            guard bound.signal.sequence < signal.sequence, bound.signal.phase != .ended, !staleUnmute else { return }
        } else {
            if self.restoredWithoutWindow, let followed = self.followedPage,
               followed.samePage(as: sample), signal.sequence > followed.signal.sequence, signal.phase == .ended {
                self.followedPage = nil
                self.restoredWithoutWindow = false
            }
            if let veto = self.unverifiedMute {
                guard veto.samePage(as: sample), veto.signal.phase != .ended,
                      signal.sequence >= veto.signal.sequence else { return }
                if signal.phase != .connected {
                    self.pendingPage = nil
                    self.unverifiedMute = sample
                    if signal.phase == .ended { self.speakers?.retire() }
                    return
                }
                // AX can revisit a pending page. That is neither a second heartbeat
                // after silence nor another opportunity to pass the two-second delay.
                if confirmation == nil, !staleUnmute, age < MeetingBrowserSignals.lifetime {
                    self.liftOwnMute(veto, with: sample, now: now)
                    self.vetoHeard = sample.receivedAt
                }
            }
            // The new page of a continued call closes the microphone also while another tab is in a call.
            if let call = self.reopened, signal.phase == .connected, signal.mute == .muted, confirmation == nil,
               age < MeetingBrowserSignals.lifetime, Self.continues(call, sample),
               self.moduleID == nil || sample.matches(self.application, moduleID: self.moduleID, document: self.document) {
                self.unverifiedMute = sample
                self.pageMuted = true
                self.observePageMute(sample, now: now)
            }
            let selectedChrome = self.selection?.bundleIdentifier == "com.google.Chrome"
            if let followed = self.followedPage, self.unverifiedMute == nil, self.reopened == nil, confirmation == nil,
               followed.samePage(as: sample), signal.sequence > followed.signal.sequence,
               signal.phase == .connected, signal.mute == .muted, age < MeetingBrowserSignals.lifetime,
               self.moduleID == nil || sample.matches(self.application, moduleID: self.moduleID, document: self.document) {
                self.unverifiedMute = sample
                self.pageMuted = true
                self.observePageMute(sample, now: now)
            }
            guard age < MeetingBrowserSignals.lifetime, sample.unique, signal.phase == .connected, !staleUnmute else {
                self.pendingPage = nil
                return
            }
            // A URL from an old AX read does not identify a new browser
            // document. Require a joint observation of the same room, mute
            // state and window after the page sample, or an explicit choice.
            if self.moduleID != nil, !sample.matches(self.application, moduleID: self.moduleID, document: self.document) { return }
            if let call = self.reopened, !Self.continues(call, sample) { return }
            // A different room cannot displace the page whose next mute we still need.
            let competing = self.restoredWithoutWindow && self.moduleID == nil && self.followedPage?.samePage(as: sample) == false
            if selectedChrome, confirmation == nil, !competing {
                self.followedPage = sample
            }
            let verified = confirmation.map { Self.agrees($0, with: sample) } ?? false
            // A selection identifies the page, but cannot override an independent
            // mute in a window that has never agreed with that page.
            let windowVeto = self.moduleID != nil && self.transition.state == .muted && self.ownMuteSince == nil
            let userPicked = selectedChrome && sample.pinned && self.reopened == nil && !windowVeto && !self.disputedWindowMute
            // A mute can still close the gate, but an old sample cannot bind to
            // a different tab that opened the same room while AX was reading.
            let current = sample.activity == nil || sample.currentPairRevision != nil
            guard current && (verified || userPicked) else {
                self.pendingPage = current ? sample : nil
                // A competing page can close the gate, but cannot take ownership.
                // Its departure must not retire the original page or reopen audio.
                if selectedChrome, signal.mute == .muted, confirmation == nil {
                    if !competing { self.unverifiedMute = sample }
                    self.pageMuted = true
                    self.observePageMute(sample, now: now)
                }
                return
            }
            self.pendingPage = nil
            self.unverifiedMute = nil
            self.restoredWithoutWindow = false
            self.disputedWindowMute = false
            self.followedPage = sample
            if self.moduleID == nil { self.onStatus(.bound) }
        }
        let previous = self.boundPage
        self.boundPage = sample
        // A bound heartbeat can confirm an unchanged state. A veto by an
        // unverified page or an ambiguous unmute cannot establish synchronization.
        defer {
            if signal.phase == .ended {
                self.microphoneConfirmation.clear(report: self.onStatus)
            } else if signal.phase == .connected, sample.unique, sample.activity == nil || sample.currentPairRevision != nil,
                      (signal.mute == .muted && self.transition.state == .muted) ||
                      (signal.mute == .unmuted && self.transition.state == .unmuted && !self.pageMuted) {
                self.microphoneConfirmation.confirm(at: sample.sampledAt, report: self.onStatus)
            }
        }
        // A new document can reuse the room URL. Neither an outstanding AX
        // read nor a resumed recorder may carry naming across that boundary.
        if signal.phase == .ended { self.speakers?.retire() }
        if signal.phase == .ended || signal.mute == .muted {
            self.pageMuted = true
            self.observePageMute(sample, now: now)
        } else if (previous?.sampledAt ?? 0) <= sample.sampledAt, sample.canUnmute(at: self.hostTime()) {
            // A delayed heartbeat or an AX result queued before the last mute
            // is not an unmute. All grants still pass through the PTT latch,
            // local user intent, the delivery fence and the PCM time checks.
            guard self.pageMuted || previous == nil || previous?.unique != true ||
                    previous?.signal.mute != .unmuted else { return }
            if self.transition.observe(.unmuted, at: sample.sampledAt) {
                self.pageMuted = false
                self.publish(.unmuted, at: sample.receivedAt)
            }
        }
    }

    /// A reload or a rejoin gives the same room a new page. The old one can never report an unmute, so keeping
    /// it would silence the user until the recording ends. The last state stays in force here: the new page
    /// must agree with the call window first, exactly like the first page of a recording.
    private func releaseReopenedPage(for sample: MeetingBrowserMuteSample) {
        guard let old = self.boundPage ?? self.unverifiedMute, !old.samePage(as: sample), sample.signal.phase == .connected else { return }
        let now = self.hostTime()
        let hidden = self.releasedPage.flatMap { $0.samePage(as: sample) ? $0 : nil }
        if hidden != nil {
            // The original page takes its call back. Its mute counts at once, its unmute only without a competitor:
            // until then the current page has to stay bound, or its next mute would be lost.
            guard sample.signal.mute == .muted || sample.canUnmute(at: now) else { return }
        } else {
            // The browser can lose the last message of a page. Its heartbeats then stop.
            let gone = old.signal.phase != .connected ||
                MeetingMicrophoneMuteMonitor.elapsed(since: old.receivedAt, until: now) >= MeetingBrowserSignals.lifetime
            guard gone, sample.unique, old.signal.provider == sample.signal.provider else { return }
        }
        let call = self.moduleID == nil && self.reopened != nil
            ? ReopenedCall(at: now, application: self.reopened?.application, moduleID: self.reopened?.moduleID, document: self.reopened?.document)
            : ReopenedCall(at: now, application: self.application, moduleID: self.moduleID, document: self.document)
        // A call that ended before any window named its room stays over.
        guard hidden != nil || (Self.continues(call, sample) && (call.moduleID != nil || old.signal.phase != .ended)) else { return }
        self.releasedPage = hidden == nil && old.signal.phase != .ended ? self.boundPage : nil
        self.boundPage = hidden
        self.microphoneConfirmation.clear(report: self.onStatus)
        self.reopened = call
        self.unverifiedMute = nil
        self.pendingPage = nil
        self.moduleID = nil
        self.application?.windowID = nil
        self.windowID = nil
        self.document = nil
        self.documentVersion = nil
        self.pageConfirmedByWindow = false
        self.ownedChord = nil
        if self.transition.retireTemporaryGrant(at: now) { self.publish(.muted, at: now, unsafeStart: now, refine: true) }
    }

    /// Before any window reading nothing names the room, so the user has to select the new page.
    private static func continues(_ call: ReopenedCall, _ sample: MeetingBrowserMuteSample) -> Bool {
        call.moduleID == nil ? sample.pinned : sample.matches(call.application, moduleID: call.moduleID, document: call.document)
    }

    /// macOS can hide the call window for a whole meeting, and then nothing ever confirms the page. A page that
    /// closed the microphone with its own mute may take exactly that mute back. This binds no window and grants
    /// nothing beyond the state before the mute. After a reload or a rejoin the window still has to agree.
    /// A readable window answers within two seconds, so it goes first. A page that was silent in between has to
    /// report once more. Its next heartbeat comes four seconds later.
    private func liftOwnMute(_ veto: MeetingBrowserMuteSample, with sample: MeetingBrowserMuteSample, now: UInt64) {
        guard let ownMuteSince, self.pageMuted, !self.disputedWindowMute, self.reopened == nil, sample.unique, sample.canUnmute(at: now),
              MeetingMicrophoneMuteMonitor.elapsed(since: ownMuteSince, until: now) >= 2,
              MeetingMicrophoneMuteMonitor.elapsed(since: self.vetoHeard, until: now) < MeetingBrowserSignals.lifetime,
              sample.signal.sequence > veto.signal.sequence,
              self.moduleID == nil || sample.matches(self.application, moduleID: self.moduleID, document: self.document),
              self.transition.observe(.unmuted, at: sample.sampledAt) else { return }
        self.restoredWithoutWindow = self.moduleID == nil
        self.followedPage = sample
        self.pageMuted = false
        self.unverifiedMute = nil
        self.publish(.unmuted, at: sample.receivedAt)
    }

    private func observePageMute(_ sample: MeetingBrowserMuteSample, now: UInt64) {
        if !self.reportedMute, sample.signal.mute == .muted {
            self.reportedMute = true
            self.onStatus(.microphoneMuted)
        }
        if self.transition.observe(.muted, at: now) {
            self.publish(.muted, at: now, unsafeStart: sample.sampledAt)
        }
    }

    func requestPoll() {
        self.queue.async {
            guard self.running else { return }
            if let rendered = self.rendered { rendered.requestPoll(); return }
            self.microphoneConfirmation.expire(at: self.hostTime(), report: self.onStatus)
            guard !self.pageEnded else { return }
            if self.transition.temporaryUnmute, let application = self.application, let window = self.windowID,
               !self.probe.ownsFocus(application: application, windowID: window, boundDocument: self.document, documentVersion: self.documentVersion) {
                self.ownedChord = nil
                let now = self.hostTime()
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
                // The call can be rejoined, so a reading that its end interrupts must not block later ones.
                guard !self.pageEnded else { self.pending = false; return }
                guard let rows else { self.probeFailures += 1; self.pending = false; return }
                let valid = rows.filter { row in
                    row.snapshot.processID == target.processID && row.snapshot.bundleIdentifier == target.bundleIdentifier
                        && row.evidence.callState != .indeterminate
                }
                self.poll(remaining.dropFirst(), positives: positives + valid, generation: generation)
            }
        }
    }

    private static func agrees(_ observation: MeetingCommunicationObservation, with page: MeetingBrowserMuteSample) -> Bool {
        observation.evidence.callState == .inCall && observation.acquiredAtHostTime >= page.sampledAt &&
            ((observation.evidence.microphoneState == .muted && page.signal.mute == .muted) ||
             (observation.evidence.microphoneState == .unmuted && page.signal.mute == .unmuted))
    }

    /// Run before storing the AX document. A late answer for another tab must
    /// not become permanent just because that tab left while AX was reading.
    private func canBindWindow(_ observation: MeetingCommunicationObservation, application: MeetingApplicationIdentity) -> Bool {
        // A disputed window mute outlives the page that introduced the conflict.
        // Page departure, silence and explicit selection do not resolve it.
        if !self.disputedWindowMute {
            guard self.restoredWithoutWindow, let followed = self.followedPage, self.unverifiedMute == nil else { return true }
            guard let pendingPage else {
                guard !self.pageMuted else { return false }
                return followed.matches(application, moduleID: observation.evidence.moduleID, document: observation.snapshot.documentURL)
                    || followed.activity?.isQuiet(at: observation.acquiredAtHostTime) == true
            }
            if pendingPage.samePage(as: followed) { return true }
        }
        guard let pendingPage else { return false }
        return Self.agrees(observation, with: pendingPage)
            && MeetingMicrophoneMuteMonitor.elapsed(since: pendingPage.sampledAt, until: self.hostTime()) < MeetingBrowserSignals.lifetime
    }

    private func consume(_ allPositive: [MeetingCommunicationObservation]) {
        let connected = allPositive.filter { $0.evidence.callState == .inCall || $0.evidence.callState == .onHold }
        // Until an all-audio source is bound, ringing in another application is unrelated.
        let positive = self.windowID == nil && (self.application == nil || !connected.isEmpty) ? connected : allPositive
        self.pollRounds += 1
        if positive.count == 1 { self.oneCallRounds += 1 } else if positive.count > 1 { self.severalCallsRounds += 1 }
        guard positive.count == 1, let observation = positive.first,
              MeetingMicrophoneMuteMonitor.elapsed(since: observation.acquiredAtHostTime, until: self.hostTime()) <= 0.65,
              observation.acquiredAtHostTime >= self.reopened?.at ?? 0 else { return }
        if self.moduleID != nil {
            guard self.moduleID == observation.evidence.moduleID, self.windowID == observation.snapshot.windowID,
                  self.document == observation.snapshot.documentURL, self.documentVersion == observation.documentVersion else { return }
        } else if observation.evidence.callState == .inCall || observation.evidence.callState == .onHold {
            guard !observation.muteOnly else { return }
            let source = observation.snapshot
            let bound = MeetingApplicationIdentity(bundleIdentifier: source.bundleIdentifier, processID: source.processID,
                                                  displayName: source.bundleIdentifier, windowID: source.windowID)
            // An unconfirmed open is a short-lived candidate. It must not
            // prevent detection of a different native call after the extension
            // disappears. Keep any outstanding mute veto until it is resolved.
            if let pending = self.pendingPage, pending.signal.mute == .unmuted,
               !pending.canUnmute(at: self.hostTime()) {
                self.pendingPage = nil
            }
            if let page = self.boundPage ?? self.pendingPage ?? self.unverifiedMute {
                // A different tab can show the very same room. Do not pin its
                // AX document while our only evidence predates a competing call.
                guard page.activity == nil || page.currentPairRevision != nil,
                      page.matches(bound, moduleID: observation.evidence.moduleID, document: source.documentURL)
                else { return }
            } else if self.reopened != nil {
                return // Without a page nothing says that this window shows the same call.
            }
            guard self.canBindWindow(observation, application: bound) else {
                if observation.evidence.microphoneState == .muted || observation.evidence.callState == .onHold {
                    self.disputedWindowMute = true
                    self.reportMuteIfShown(observation.evidence)
                    if self.transition.observe(.muted, at: observation.acquiredAtHostTime) {
                        self.publish(.muted, at: observation.acquiredAtHostTime)
                    }
                }
                return
            }
            self.application = bound
            self.moduleID = observation.evidence.moduleID
            self.windowID = source.windowID
            self.document = source.documentURL
            self.documentVersion = observation.documentVersion
            if self.boundPage == nil { self.onStatus(.bound) }
            if let registration = self.modules.registration(id: observation.evidence.moduleID),
               registration.renderedBundleIdentifiers.contains(bound.bundleIdentifier), let factory = registration.renderedFactory {
                let binding = MeetingRenderedMicrophoneBinding(observation: observation, previous: self.transition.state)
                self.reportMuteIfShown(observation.evidence)
                let rendered = factory(bound, binding, self.speakers, self.onStatus, self.handler)
                self.rendered = rendered
                self.logger("Meeting mute_observation bound module=\(observation.evidence.moduleID) method=rendered")
                rendered.start()
                return
            }
            self.logger("Meeting mute_observation bound module=\(observation.evidence.moduleID) method=accessibility")
        }
        if observation.muteOnly {
            // This cannot establish ownership. A prior confirmation of this exact
            // document remains valid for a later, fully verified native recovery.
            self.pendingPage = nil
            self.ownMuteSince = nil
            if self.transition.observe(.muted, at: observation.acquiredAtHostTime) {
                self.publish(.muted, at: observation.acquiredAtHostTime)
            }
            return
        }
        if let pendingPage {
            self.pendingPage = nil
            self.consumePage(pendingPage, confirmation: observation)
        }
        if observation.evidence.callState == .inCall, let speakers = self.speakers,
           let page = self.modules.registration(id: observation.evidence.moduleID)?.speakerPage,
           let version = self.documentVersion, let document = self.document {
            speakers.request(page, document: document, version: version, pair: self.confirmedPair(at: observation.acquiredAtHostTime))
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
        if let page = self.boundPage, let state, observation.evidence.callState == .inCall,
           page.signal.phase == .connected, page.unique, page.activity == nil || page.currentPairRevision != nil,
           self.documentVersion?.frames.isEmpty == false,
           observation.acquiredAtHostTime >= page.sampledAt,
           MeetingMicrophoneMuteMonitor.elapsed(since: page.receivedAt, until: observation.acquiredAtHostTime) < MeetingBrowserSignals.lifetime,
           (state == .muted && page.signal.mute == .muted || state == .unmuted && page.signal.mute == .unmuted) {
            // Both sources agree while the page is still live. Only this
            // exact AX document may take over if Chrome later goes silent.
            self.pageConfirmedByWindow = true
        }
        if state == .muted { self.ownMuteSince = nil }
        if state == .unmuted, self.disputedWindowMute { return }
        if state == .unmuted, self.pageMuted {
            guard let page = self.boundPage, self.pageConfirmedByWindow,
                  page.signal.phase != .ended,
                  page.activity?.isQuiet(at: observation.acquiredAtHostTime) ?? page.unique,
                  self.pageEvidenceExpired(at: observation.acquiredAtHostTime, after: page.receivedAt)
            else { return }
        }
        if self.transition.observe(state, at: observation.acquiredAtHostTime) {
            if state == .unmuted { self.pageMuted = false }
            self.publish(self.transition.state, at: observation.acquiredAtHostTime)
        }
        if observation.evidence.callState == .ended {
            self.microphoneConfirmation.clear(report: self.onStatus)
        } else if observation.evidence.callState == .inCall, let state, state == self.transition.state {
            self.microphoneConfirmation.confirm(at: observation.acquiredAtHostTime, report: self.onStatus)
        }
    }

    /// Two visible tiles alone cannot tell a pair from a cropped group.
    /// A pinned browser page must supply an independent count for the same
    /// verified room within one heartbeat. Never infer speech from this count.
    private func confirmedPair(at time: UInt64) -> MeetingBrowserMuteSample? {
        guard let page = self.boundPage, page.currentPairRevision != nil, page.pinned, self.pageConfirmedByWindow,
              page.signal.phase == .connected, page.signal.participants == 2,
              page.signal.activeSpeakers == 0, page.signal.sharing == .inactive,
              time >= page.sampledAt, (self.lastCompetingPage ?? 0) < page.sampledAt,
              MeetingMicrophoneMuteMonitor.elapsed(since: page.sampledAt, until: time) <= 4.5,
              page.matches(self.application, moduleID: self.moduleID, document: self.document) else { return nil }
        return page
    }

    private func pageEvidenceExpired(at time: UInt64, after receipt: UInt64) -> Bool {
        let latest = max(receipt, self.lastCompetingPage ?? 0)
        return time > latest && MeetingMicrophoneMuteMonitor.elapsed(since: latest, until: time) >= MeetingBrowserSignals.lifetime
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
            let now = self.hostTime()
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
                    // A delayed key-up still narrows the PCM boundary after an
                    // end event, but that document cannot own a new key-down.
                    guard !self.pageEnded else { return }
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
        guard !self.pageEnded || observation.state == .muted else { return }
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
                self.running = false; self.stopped = true; self.generation &+= 1
                self.pendingPage = nil
                self.unverifiedMute = nil
                self.boundPage = nil
                self.followedPage = nil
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
        let now = self.hostTime()
        self.handler(.init(state: state, observedAtHostTime: state == .muted ? now : observed,
            generation: self.generation, unsafeStartHostTime: unsafeStart ?? (state == .muted ? observed : nil), refinementUntilHostTime: until))
        if state == .muted { self.transition.negativeWasProcessed(at: self.hostTime()) }
    }
}
#endif
