import AVFoundation

@MainActor
protocol MeetingPlaybackAudioSessionControlling {
    func activate() throws
    func deactivate()
}

/// Playback owns activation only while playing. Capture retains its own category and route policy.
@MainActor
final class MeetingPlaybackAudioSession: MeetingPlaybackAudioSessionControlling {
#if os(iOS)
    private let session: any MeetingPlaybackSystemAudioSession
    private var ownsActivation = false

    init(session: any MeetingPlaybackSystemAudioSession = AVAudioSession.sharedInstance()) {
        self.session = session
    }
#endif

    func activate() throws {
#if os(iOS)
        // The default/previous recording category can respect Silent or use an input route.
        // Media playback remains audible in Silent and lets iOS keep the user's headphones.
        try self.session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        self.ownsActivation = true
        do { try self.session.setActive(true, options: []) }
        catch { self.deactivate(); throw error }
#endif
    }

    func deactivate() {
#if os(iOS)
        guard self.ownsActivation else { return }
        self.ownsActivation = false
        // A newer capture owner must never be deactivated by an old playback callback.
        guard self.session.category == .playback, self.session.mode == .default,
              self.session.categoryOptions == [.mixWithOthers] else { return }
        try? self.session.setActive(false, options: [.notifyOthersOnDeactivation])
#endif
    }
}

#if os(iOS)
@MainActor
protocol MeetingPlaybackSystemAudioSession {
    var category: AVAudioSession.Category { get }
    var mode: AVAudioSession.Mode { get }
    var categoryOptions: AVAudioSession.CategoryOptions { get }
    func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode,
                     options: AVAudioSession.CategoryOptions) throws
    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws
}

extension AVAudioSession: MeetingPlaybackSystemAudioSession {}
#endif
