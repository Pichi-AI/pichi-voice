import Foundation
import ScreenCaptureKit

// MARK: - Pichi additions to types the parent declares in MeetingCaptureEngine.swift

nonisolated extension MeetingCaptureOwnershipGate {
    enum RouteReplacementFailure: Equatable {
        /// A non-transient error, or a producer that may still run: the recording ends.
        case terminal
        /// Stop, or a rebuild that already owns the stopped stream, needs nothing from the handoff.
        case alreadyOwned
        /// The handoff claims rebuild ownership of the stopped stream and reports the source lost.
        case claimRebuild
    }

    /// A route handoff whose replacement failed after the old producer was stopped and drained.
    static func routeReplacementFailure(mayRebuild: Bool, stopping: Bool, rebuilding: Bool) -> RouteReplacementFailure {
        guard mayRebuild else { return .terminal }
        guard !stopping, !rebuilding else { return .alreadyOwned }
        return .claimRebuild
    }

    /// A failed AEC restart may resume raw speech only for the exact recovered producer.
    /// A route revision alone is insufficient when a second recovery replaces that stream.
    static func mayResumeMicrophone(
        reserved: MeetingCaptureStreamOwnership,
        current: MeetingCaptureStreamOwnership,
        stopping: Bool,
        rebuilding: Bool,
        currentStreamStopped: Bool
    ) -> Bool {
        !stopping && !rebuilding && !currentStreamStopped && reserved == current
    }
}

nonisolated extension MeetingCaptureSourceCatalog {
    /// Selected-application source of `MeetingSessionCoordinator.defaultConfiguration`.
    /// `requirePreferredApplication` is the detection prompt's Start: the prompt named one call
    /// app, so that exact process is recorded or the start fails. A saved fixed source still
    /// chooses manual, menu bar and source-prompt starts, but it cannot replace the app the prompt
    /// named: a saved Chrome must not record a silent Chrome track through a Zoom call.
    /// Without the requirement a saved fixed source wins and Automatic follows the hint.
    static func defaultApplication(
        defaults: MeetingRecordingDefaults,
        applications: [MeetingApplicationIdentity],
        preferredBundleIdentifier: String?,
        preferredWindowID: UInt32?,
        preferredProcessID: Int32?,
        requirePreferredApplication: Bool
    ) throws -> MeetingApplicationIdentity {
        var resolved: MeetingApplicationIdentity
        if requirePreferredApplication || defaults.usesAutomaticApplication {
            resolved = try self.resolveApplication(
                from: applications,
                preferredBundleIdentifier: preferredBundleIdentifier,
                preferredProcessID: preferredProcessID,
                requirePreferredApplication: requirePreferredApplication
            )
        } else {
            guard let saved = try MeetingRecordingSourceResolver.resolve(
                mode: .onlineCall,
                source: MeetingRecordingSource(defaults: defaults),
                target: nil,
                applications: applications
            ) else { throw MeetingCaptureError.applicationNotSelected }
            resolved = saved
        }
        if let preferredWindowID, resolved.bundleIdentifier == preferredBundleIdentifier {
            resolved.windowID = preferredWindowID
        }
        return resolved
    }

    /// Recording admission preserves the selected process, including the detected window.
    /// Only an explicit in-room choice may omit application audio.
    static func resolveRecordingApplication(
        mode: MeetingCaptureMode,
        usesAutomaticApplication: Bool,
        selectedApplication: MeetingApplicationIdentity?,
        automaticTarget: MeetingAutoDetector.ResolvedTarget?,
        applications: [MeetingApplicationIdentity]
    ) throws -> MeetingApplicationIdentity? {
        guard mode == .onlineCall else { return nil }
        if usesAutomaticApplication {
            guard let automaticTarget else { throw MeetingCaptureError.applicationNotSelected }
            guard var match = applications.first(where: {
                $0.bundleIdentifier == automaticTarget.bundleIdentifier && $0.processID == automaticTarget.pid
            }) else {
                throw MeetingCaptureError.applicationUnavailable(automaticTarget.bundleIdentifier)
            }
            match.windowID = automaticTarget.windowID
            return match
        }
        guard let selectedApplication else { throw MeetingCaptureError.applicationNotSelected }
        guard var match = applications.first(where: {
            $0.bundleIdentifier == selectedApplication.bundleIdentifier && $0.processID == selectedApplication.processID
        }) else {
            throw MeetingCaptureError.applicationUnavailable(selectedApplication.displayName)
        }
        match.windowID = selectedApplication.windowID
        return match
    }
}

nonisolated extension MeetingRawMicrophoneProtection {
    /// A route observation is independent of PCM delivery. In particular, mute quarantine can
    /// leave the last observed sample at the previous splice for the entire one-shot rebind.
    /// Keep the unknown interval, then persist a new boundary even if no new PCM has arrived.
    static func persistResume(
        _ protection: MeetingMicrophoneEchoProtection,
        observedAtSeconds: Double,
        writer: MeetingAudioChunkWriter,
        gate: MeetingMicrophoneTranscriptGate,
        epoch: UInt64
    ) async throws -> Bool {
        guard protection.admitsTranscript, observedAtSeconds.isFinite, observedAtSeconds >= 0 else { return false }
        var recorded = false
        // Opening admission needs the durable receipt (docs/development/recording-reliability.md:
        // metadata receipts control live transcription admission). The track keeps its
        // conservative era until the journal succeeds; a failure propagates and the gate stays
        // closed. Capture never waits for this: PCM keeps flowing on its own queue.
        try await writer.updateTrackMetadata { track in
            guard gate.invalidationEpoch == epoch,
                  var eras = track.captureEras, !eras.isEmpty,
                  observedAtSeconds > (eras.last?.startSeconds ?? -.infinity)
            else { return }
            var resumed = eras[eras.index(before: eras.endIndex)]
            resumed.echoProtection = protection
            resumed.startSeconds = observedAtSeconds
            resumed.settledConfig = nil
            resumed.clockDrift = nil
            eras.append(resumed)
            track.captureEras = eras
            recorded = true
        }
        return recorded
    }
}

nonisolated extension MeetingScreenCaptureAudioSettings {
    /// Selected-application audio follows the resolved process across its window transitions.
    /// A display hosts the filter; it does not authorize audio from other applications.
    static func contentFilter(
        for source: MeetingApplicationAudioSource,
        applications: [SCRunningApplication],
        displays: [SCDisplay],
        allowApplicationRelaunch: Bool = false
    ) throws -> (filter: SCContentFilter, scope: MeetingCaptureScope) {
        switch source {
        case .systemAudio:
            guard let display = displays.first else { throw MeetingCaptureError.noCaptureDisplay }
            return (SCContentFilter(display: display, excludingApplications: [], exceptingWindows: []), .systemAudio)
        case let .application(application):
            if application.capturesAllInstances == true {
                let matching = applications.filter { $0.bundleIdentifier == application.bundleIdentifier && $0.processID > 0 }
                guard !matching.isEmpty else { throw MeetingCaptureError.applicationUnavailable(application.displayName) }
                guard let display = displays.first else { throw MeetingCaptureError.noCaptureDisplay }
                return (SCContentFilter(display: display, including: matching, exceptingWindows: []), .display)
            }
            let candidates = applications.map {
                MeetingApplicationIdentity(bundleIdentifier: $0.bundleIdentifier, processID: $0.processID,
                                           displayName: $0.applicationName)
            }
            var requested = application
            // Only recovery may rebind a selected bundle after its original process exits. Several
            // running copies stay ambiguous: recovery reports that and keeps retrying until one remains.
            if allowApplicationRelaunch, !candidates.contains(where: {
                $0.processID == application.processID && $0.bundleIdentifier == application.bundleIdentifier
            }) {
                requested.processID = nil
            }
            let source = MeetingRecordingSource(application: requested)
            let resolved = try allowApplicationRelaunch
                ? MeetingRecordingSourceResolver.resolveRecovery(source: source, applications: candidates)
                : MeetingRecordingSourceResolver.resolve(mode: .onlineCall, source: source, target: nil, applications: candidates)
            guard let runningApplication = applications.first(where: { $0.processID == resolved?.processID }) else {
                throw MeetingCaptureError.applicationUnavailable(application.displayName)
            }
            let display = application.displayID.flatMap { displayID in
                displays.first(where: { $0.displayID == displayID })
            } ?? displays.first
            guard let display else { throw MeetingCaptureError.noCaptureDisplay }
            return (SCContentFilter(display: display, including: [runningApplication], exceptingWindows: []), .display)
        }
    }
}

nonisolated extension MeetingAVCaptureFailureAdmission {
    /// A timing loss of the current candidate is charged at once only after its gate committed.
    /// Before that its PCM still waits behind the gate, which holds the loss for the flush
    /// (`takeDeferredTimingLoss()`), so a discarded candidate takes its loss along.
    static func chargesTimingLossNow(accepted: Bool, gate: MeetingVoiceProcessingCommitGate) -> Bool {
        accepted && gate.admitTimingLoss()
    }
}
