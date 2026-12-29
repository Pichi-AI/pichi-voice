import CoreGraphics
import Foundation

nonisolated enum MeetingScreenTarget: Equatable, Sendable {
    case display, window, application, region
}

nonisolated extension MeetingVideoWindow {
    var screenTarget: MeetingScreenTarget? {
        switch screenSelection {
        case .display: .display
        case .region: .region
        case .window: .window
        case .application: .application
        case nil: nil
        }
    }

    var display: Display? {
        switch screenSelection {
        case let .display(display), let .region(display, _), let .application(display, _): display
        case .window, nil: nil
        }
    }

    var displayID: UInt32? { display?.id }
    var displaySize: CGSize? { display?.frame.size }

    /// Display-local points from the top left. Round inward so a fractional drag
    /// never grants access to a pixel outside the selection.
    func cropping(to rect: CGRect) -> MeetingVideoWindow? {
        guard case let .display(display) = screenSelection,
              rect.origin.x.isFinite, rect.origin.y.isFinite, rect.size.width.isFinite, rect.size.height.isFinite,
              rect.size.width > 0, rect.size.height > 0,
              CGRect(origin: .zero, size: display.frame.size).contains(rect) else { return nil }
        let left = ceil(rect.minX), top = ceil(rect.minY)
        let crop = CGRect(x: left, y: top, width: floor(rect.maxX) - left, height: floor(rect.maxY) - top)
        guard crop.size.width >= 2, crop.size.height >= 2 else { return nil }
        var choice = self
        choice.screenSelection = .region(display, Bounds(rect: crop))
        return choice
    }

    var sourceRect: CGRect? {
        guard case let .region(_, bounds) = screenSelection else { return nil }
        return bounds.rect
    }

    /// Keep the chosen display and process instance pinned, including during idle frames.
    func matchesSource(currentDisplay: Display?, startedMicros: UInt64?) -> Bool {
        guard display == currentDisplay else { return false }
        switch screenSelection {
        case let .application(_, started), let .window(started, _): return started == startedMicros
        case let .region(display, bounds):
            var base = self
            base.screenSelection = .display(display)
            return base.cropping(to: bounds.rect) == self
        case .display, nil: return true
        }
    }

    /// An online call keeps its title check even when selected through the unified picker.
    func forRecording(mode: MeetingCaptureMode) -> Self {
        guard mode.capturesComputerAudio, case let .window(started, _) = self.screenSelection else { return self }
        var pinned = self
        pinned.screenSelection = .window(startedMicros: started, bindTitle: true)
        return pinned
    }

    func permitsVideo(in configuration: MeetingCaptureConfiguration) -> Bool {
        guard configuration.audioStorageMode == .retainedFiles, configuration.requiresEncryptedPersistence != true else { return false }
        if screenSelection != nil { return true }
        return configuration.mode == .onlineCall && (configuration.effectiveApplicationAudioScope == .systemAudio ||
            (configuration.application != nil && belongs(to: configuration.application)))
    }

    func matchesWindow(id: UInt32, pid: Int32, title: String?) -> Bool {
        guard self.id == id, processID == pid else { return false }
        switch screenSelection {
        case nil: return self.title == title
        case let .window(_, bindTitle): return !bindTitle || self.title == title
        default: return false
        }
    }
}
