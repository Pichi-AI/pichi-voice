#if os(iOS)
@preconcurrency import AVFoundation
import Foundation
import UIKit

/// A system event that can silence an iPhone or iPad microphone, or let the app start it again.
nonisolated enum IOSMeetingCaptureSignal: Equatable, Sendable {
    case interruptionBegan
    case interruptionEnded(shouldResume: Bool)
    case routeChanged
    case configurationChanged
    case mediaServicesLost
    case mediaServicesReset
    case applicationBecameActive
    case applicationEnteredBackground

    static let notificationNames: [Notification.Name] = [
        AVAudioSession.interruptionNotification, AVAudioSession.routeChangeNotification,
        AVAudioSession.mediaServicesWereLostNotification, AVAudioSession.mediaServicesWereResetNotification,
        .AVAudioEngineConfigurationChange,
        UIApplication.didBecomeActiveNotification, UIApplication.didEnterBackgroundNotification,
    ]

    init?(_ notification: Notification) {
        switch notification.name {
        case AVAudioSession.interruptionNotification:
            guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return nil }
            switch type {
            case .began: self = .interruptionBegan
            case .ended:
                let options = AVAudioSession.InterruptionOptions(
                    rawValue: notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
                self = .interruptionEnded(shouldResume: options.contains(.shouldResume))
            @unknown default: return nil
            }
        case AVAudioSession.routeChangeNotification: self = .routeChanged
        case AVAudioSession.mediaServicesWereLostNotification: self = .mediaServicesLost
        case AVAudioSession.mediaServicesWereResetNotification: self = .mediaServicesReset
        case .AVAudioEngineConfigurationChange: self = .configurationChanged
        case UIApplication.didBecomeActiveNotification: self = .applicationBecameActive
        case UIApplication.didEnterBackgroundNotification: self = .applicationEnteredBackground
        default: return nil
        }
    }
}

/// Decides when a silenced recording pauses, restarts, keeps waiting or ends. It owns no audio
/// object and no clock: its owner carries out the actions and reports each restart's outcome.
nonisolated struct IOSMeetingCaptureRecovery: Sendable {
    enum Action: Equatable, Sendable {
        /// Close admission and record the gap. The recording itself continues.
        case pause
        /// Forget a scheduled restart: the system took the microphone again.
        case cancelRestart
        /// The system restarted its audio services, so every audio object must be recreated.
        case rebuildInput
        case restart(after: Duration)
        /// End the recording: the microphone did not come back.
        case giveUp
    }

    /// About eight seconds in all, the same doubling the Mac stream replacement starts with.
    static let restartDelays: [Duration] = [
        .zero, .milliseconds(250), .milliseconds(500), .seconds(1), .seconds(2), .seconds(4),
    ]

    private(set) var isPaused = false
    private(set) var isInterrupted = false
    private(set) var areServicesLost = false
    /// Recording starts from the foreground.
    private(set) var isApplicationActive = true
    private var attempts = 0
    private var isMicrophoneMissing = false
    /// False while the interruption may still be going on: a failed probe then only keeps waiting.
    private var isRestartDefinitive = false

    mutating func receive(_ signal: IOSMeetingCaptureSignal, isInputHealthy: Bool,
                          isMicrophoneAvailable: Bool) -> [Action] {
        switch signal {
        case .interruptionBegan:
            self.isInterrupted = true
            return self.pause() + [.cancelRestart]
        case let .interruptionEnded(shouldResume):
            self.isInterrupted = false
            // Without the system's invitation a background app waits to be opened again.
            guard self.isPaused, !self.areServicesLost, shouldResume || self.isApplicationActive else { return [] }
            return self.restart(definitive: true)
        case .applicationEnteredBackground:
            self.isApplicationActive = false
            return []
        case .applicationBecameActive:
            self.isApplicationActive = true
            // The end of an interruption is not guaranteed to be delivered.
            guard self.isPaused, !self.areServicesLost else { return [] }
            return self.restart(definitive: !self.isInterrupted)
        case .routeChanged:
            guard !self.isInterrupted, !self.areServicesLost else { return [] }
            if !self.isPaused {
                guard !isInputHealthy else { return [] }
                self.isMicrophoneMissing = !isMicrophoneAvailable
                return self.pause() + self.restart(definitive: true)
            }
            // Only a returning microphone starts the attempts over. A restart can itself change
            // the route, and that must not postpone giving up forever.
            guard isMicrophoneAvailable else { self.isMicrophoneMissing = true; return [] }
            guard self.isMicrophoneMissing else { return [] }
            self.isMicrophoneMissing = false
            return self.restart(definitive: true)
        case .configurationChanged:
            // A paused input is already being restarted or waits for another signal.
            guard !self.isPaused, !self.isInterrupted, !self.areServicesLost, !isInputHealthy else { return [] }
            return self.pause() + self.restart(definitive: true)
        case .mediaServicesLost:
            self.areServicesLost = true
            return self.pause() + [.cancelRestart]
        case .mediaServicesReset:
            self.areServicesLost = false
            self.isInterrupted = false
            return self.pause() + [.rebuildInput] + self.restart(definitive: true)
        }
    }

    mutating func restartSucceeded() {
        self.isPaused = false
        self.isInterrupted = false
        self.isMicrophoneMissing = false
        self.attempts = 0
    }

    /// A background app may be refused the microphone until it is opened again, so only a
    /// definitive restart of a foreground app ends the recording.
    mutating func restartFailed() -> [Action] {
        guard self.isPaused else { return [] }
        self.attempts += 1
        if self.attempts < Self.restartDelays.count { return [.restart(after: Self.restartDelays[self.attempts])] }
        return self.isRestartDefinitive && self.isApplicationActive ? [.giveUp] : []
    }

    private mutating func pause() -> [Action] {
        guard !self.isPaused else { return [] }
        self.isPaused = true
        return [.pause]
    }

    private mutating func restart(definitive: Bool) -> [Action] {
        self.isRestartDefinitive = definitive
        self.attempts = 0
        return [.restart(after: Self.restartDelays[0])]
    }
}
#endif
