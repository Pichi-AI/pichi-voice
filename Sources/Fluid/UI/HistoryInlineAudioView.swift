import AVFoundation
import Combine
import SwiftUI

/// Playback belongs only to this visible history entry, never to dictation capture.
struct HistoryInlineAudioView: View {
    @Environment(\.theme) private var theme
    @ObservedObject var playback: HistoryInlineAudioPlayback
    let onClose: () -> Void
    /// Pichi: where the line of the wave is held.
    @State private var held: Double?

    var body: some View {
        let look = self.theme.look, position = self.held ?? self.playback.elapsed
        TranscriptPlayerBar(isApproximate: self.playback.isApproximate, onClose: self.onClose) {
            Group {
                if let errorMessage = self.playback.errorMessage {
                    Label(AppLocalization.text(errorMessage), systemImage: "exclamationmark.triangle")
                        .fluidText(.body)
                        .foregroundStyle(look.text)
                } else if self.playback.hasPlayer {
                    HStack(spacing: self.theme.metrics.spacing.md) {
                        Button { self.playback.togglePlayback() } label: {
                            Image(systemName: self.playback.isPlaying ? "pause.fill" : "play.fill")
                        }
                        .fluidAction(size: .icon, quiet: true)
                        .accessibilityLabel(AppLocalization.text(self.playback.isPlaying ? "Pause recording" : "Play recording"))
                        Text(Self.timeLabel(position)).fluidMonospacedDigit().frame(width: 42)
                        MeetingSoundWaveSlider(
                            wave: self.playback.wave, position: position, duration: self.playback.duration, isPlaying: self.playback.isPlaying,
                            label: AppLocalization.text("Recording position"), value: Self.timeLabel(position),
                            hold: { self.held = $0 }, seek: self.playback.seek
                        )
                        Text(Self.timeLabel(self.playback.duration)).fluidMonospacedDigit().frame(width: 42)
                    }
                    .fluidText(.label)
                    .foregroundStyle(look.secondaryText)
                    .frame(minHeight: 40)
                } else {
                    ProgressView("Loading recording…").controlSize(.small)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime)) { notification in
            self.playback.didReachEnd(notification.object)
        }
        .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemFailedToPlayToEndTime)) { notification in
            self.playback.didFail(notification.object)
        }
        .onReceive(MicrophoneUse.shared.begins) { _ = self.playback.setPaused(true) }
    }

    private static func timeLabel(_ seconds: Double) -> String {
        let value = Int(max(seconds, 0))
        return String(format: "%d:%02d", value / 60, value % 60)
    }
}

extension MeetingSoundWave {
    /// A recording that is one file.
    static func read(_ file: AVURLAsset, duration: Double, show: @Sendable (MeetingSoundWave) async -> Void) async throws -> MeetingSoundWave {
        try await self.read(file, stretches: [.init(position: 0, elapsed: 0, duration: duration)], duration: duration, show: show)
    }
}

extension TranscriptSound {
    /// A recording that is one with its text. `times` are read only when a word is clicked.
    init(_ playback: HistoryInlineAudioPlayback, times: @escaping () -> TranscriptWordTimes,
         isOpen: @escaping () -> Bool, open: @escaping () -> Void, close: @escaping () -> Void) {
        self.init(
            play: { word in
                guard let place = times().place(of: word) else { return }
                if !isOpen() || playback.errorMessage != nil { open() }
                playback.play(from: place.seconds, isApproximate: !place.isExact)
            },
            setPaused: { playback.setPaused($0) }, isPlayerOpen: isOpen, closePlayer: close
        )
    }
}

// MARK: - Joined inline playback lifetime

/// Owns only this inline AVPlayer and its loading work. Capture and the shared
/// audio/history services keep their independent composition-owned lifetimes.
@MainActor
final class HistoryInlineAudioPlayback: ObservableObject, PrivateProfileTransitionParticipant {
    private struct Ticket: Sendable {
        let profile: PrivateProfileSnapshot
        let projectionRevision: UUID
        let operation: UUID
    }

    @Published private(set) var errorMessage: String?
    @Published private(set) var elapsed: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var isPlaying = false
    /// Pichi: how loud the recording is. It fills while the sound plays already.
    @Published private(set) var wave: MeetingSoundWave?
    @Published private var player: AVPlayer?
    /// Pichi: the clicked word has no time of its own, so the sound began near it.
    @Published private(set) var isApproximate = false
    /// Pichi: where a reader clicked, until the recording is there.
    private var requestedStart: Double?
    /// Pichi: a reader began to type before the recording was there. It then waits for its button.
    private var waitsForButton = false
    private var timeObserver: Any?
    private var playerTicket: Ticket?
    private var operation: UUID?
    private var retired = false
    private let profile: PrivateProfileSnapshot
    private let audioStore: DictationAudioHistoryStore
    private let profiles: PrivateProfileService
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var concealObserver: AnyCancellable?

    init() {
        self.profile = PrivateProfileStorage.current
        self.audioStore = DictationAudioHistoryStore.scoped(to: self.profile)
        self.profiles = PrivateProfileService.shared
        self.profiles.register(self)
        self.concealObserver = NotificationCenter.default.publisher(for: PrivateProfileService.willConceal)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.retired = true
                    self?.stop()
                }
            }
    }

    var hasPlayer: Bool { self.player != nil }

    private func isCurrent(_ ticket: Ticket) -> Bool {
        !Task.isCancelled && !self.retired && self.operation == ticket.operation &&
            self.profile == ticket.profile && PrivateProfileStorage.isReadable(ticket.profile) &&
            PrivateProfileStorage.acceptsNewWork && self.profiles.isPrivateDataVisible &&
            !self.profiles.isTransitioning && self.profiles.projectionRevision == ticket.projectionRevision
    }

    func start(entry: TranscriptionHistoryEntry) {
        // Capture the immutable source store before leaving the main actor.
        let audioStore = self.audioStore
        self.start { audioStore.audioFileURL(for: entry) }
    }

    /// Pichi: the same for any other recording. `file` may read the disk, so it runs off the main actor.
    func start(_ file: @escaping @Sendable () -> URL?) {
        self.stop()
        guard !self.retired, PrivateProfileStorage.isReadable(self.profile),
              PrivateProfileStorage.acceptsNewWork, self.profiles.isPrivateDataVisible,
              !self.profiles.isTransitioning else { return }
        let id = UUID()
        self.operation = id
        let ticket = Ticket(profile: self.profile, projectionRevision: self.profiles.projectionRevision, operation: id)
        let previous = Array(self.tasks.values)
        self.tasks[id] = Task { @MainActor in
            // A rapid hide/reopen joins the old loader before creating another one.
            for task in previous { await task.value }
            if self.isCurrent(ticket) { await self.load(file, ticket: ticket) }
            self.tasks.removeValue(forKey: id)
        }
    }

    private func load(_ file: @escaping @Sendable () -> URL?, ticket: Ticket) async {
        let lookup = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return Optional<URL>.none }
            return file()
        }
        var deadline: Task<Void, Never>?
        do {
            let url = await withTaskCancellationHandler {
                await lookup.value
            } onCancel: {
                lookup.cancel()
            }
            try Task.checkCancellation()
            guard self.isCurrent(ticket) else { return }
            guard let url else { throw DictationAudioHistoryError.audioMissing }
            // Pichi: some compressed files otherwise only guess where a second begins.
            let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let timeout = Task {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                asset.cancelLoading()
            }
            deadline = timeout
            let (playable, mediaDuration) = try await withTaskCancellationHandler {
                try await asset.load(.isPlayable, .duration)
            } onCancel: {
                timeout.cancel()
                asset.cancelLoading()
            }
            deadline?.cancel()
            await deadline?.value
            deadline = nil
            try Task.checkCancellation()
            guard self.isCurrent(ticket) else { return }
            guard playable, mediaDuration.seconds.isFinite, mediaDuration.seconds > 0 else {
                throw DictationAudioHistoryError.audioMissing
            }
            self.duration = mediaDuration.seconds
            let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
            self.player = player
            self.playerTicket = ticket
            self.timeObserver = player.addPeriodicTimeObserver(
                forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main
            ) { [weak self, weak player] time in
                // AVPlayer delivers this observer on the explicitly requested main queue.
                MainActor.assumeIsolated {
                    guard let self, let player, self.isCurrent(ticket), self.player === player,
                          time.seconds.isFinite else { return }
                    self.elapsed = min(max(time.seconds, 0), self.duration)
                }
            }
            self.begin(player)
            self.readWave(of: asset, ticket: ticket)
        } catch {
            deadline?.cancel()
            await deadline?.value
            guard self.isCurrent(ticket) else { return }
            // Disappearance/cancellation is silent; the bounded load deadline is a failure.
            self.errorMessage = "This recording could not be played. It may have been removed."
        }
    }

    /// Pichi: joined like a loader, because it reads the same private file.
    private func readWave(of asset: AVURLAsset, ticket: Ticket) {
        let id = UUID(), duration = self.duration
        self.tasks[id] = Task.detached(priority: .utility) { [weak self] in
            // Without the picture everything else goes on.
            let wave = await withTaskCancellationHandler {
                try? await MeetingSoundWave.read(asset, duration: duration, show: { [weak self] in await self?.show($0, for: ticket) })
            } onCancel: {
                asset.cancelLoading()
            }
            await self?.show(wave, for: ticket, endOf: id)
        }
    }

    private func show(_ wave: MeetingSoundWave?, for ticket: Ticket, endOf task: UUID? = nil) {
        if let task { self.tasks.removeValue(forKey: task) }
        guard let wave, self.isCurrent(ticket) else { return }
        self.wave = wave
    }

    /// Pichi: plays from a word, at once or as soon as the recording is there.
    func play(from seconds: Double, isApproximate: Bool) {
        guard self.operation != nil, seconds.isFinite else { return }
        self.requestedStart = seconds
        self.waitsForButton = false
        if self.isApproximate != isApproximate { self.isApproximate = isApproximate }
        guard let ticket = self.playerTicket, self.isCurrent(ticket), let player else { return }
        self.begin(player)
    }

    private func begin(_ player: AVPlayer) {
        if let requestedStart {
            self.requestedStart = nil
            self.elapsed = min(max(requestedStart, 0), self.duration)
            player.seek(to: CMTime(seconds: self.elapsed, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        guard !self.waitsForButton else { return }
        player.play()
        self.isPlaying = true
    }

    /// Pichi: pauses or goes on, and answers whether it did.
    func setPaused(_ isPaused: Bool) -> Bool {
        guard self.operation != nil, self.errorMessage == nil else { return false }
        guard self.player != nil else {
            guard self.waitsForButton != isPaused else { return false }
            self.waitsForButton = isPaused
            return true
        }
        guard self.isPlaying == isPaused, isPaused || self.elapsed < self.duration - 0.1 else { return false }
        self.togglePlayback()
        return self.isPlaying != isPaused
    }

    func togglePlayback() {
        guard let ticket = self.playerTicket, self.isCurrent(ticket), let player else { return }
        if self.isPlaying {
            player.pause()
            self.isPlaying = false
        } else {
            if self.elapsed >= self.duration - 0.1 {
                player.seek(to: .zero)
                self.elapsed = 0
                if self.isApproximate { self.isApproximate = false }
            }
            player.play()
            self.isPlaying = true
        }
    }

    func seek(to seconds: Double) {
        guard let ticket = self.playerTicket, self.isCurrent(ticket), let player, seconds.isFinite else { return }
        self.elapsed = min(max(seconds, 0), self.duration)
        if self.isApproximate { self.isApproximate = false }
        // Pichi: exactly where the line stands, also in a film, whose pictures are seconds apart.
        player.seek(to: CMTime(seconds: self.elapsed, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func didReachEnd(_ object: Any?) {
        guard let ticket = self.playerTicket, self.isCurrent(ticket),
              let item = object as? AVPlayerItem, item === self.player?.currentItem else { return }
        self.isPlaying = false
        self.elapsed = self.duration
    }

    func didFail(_ object: Any?) {
        guard let ticket = self.playerTicket, self.isCurrent(ticket),
              let item = object as? AVPlayerItem, item === self.player?.currentItem else { return }
        self.player?.pause()
        self.isPlaying = false
        self.errorMessage = "This recording could not be played."
    }

    /// Immediately retires owned playback. The task registry keeps cancelled
    /// loaders alive until the registered transition participant joins them.
    func stop() {
        self.operation = nil
        for task in self.tasks.values { task.cancel() }
        self.player?.pause()
        self.player?.currentItem?.cancelPendingSeeks()
        if let timeObserver { self.player?.removeTimeObserver(timeObserver) }
        self.timeObserver = nil
        self.player?.replaceCurrentItem(with: nil)
        self.player = nil
        self.playerTicket = nil
        self.elapsed = 0; self.duration = 0; self.isPlaying = false; self.wave = nil
        self.requestedStart = nil; self.waitsForButton = false; self.isApproximate = false
        self.errorMessage = nil
    }

    func prepareForPrivateProfileTransition() async throws {
        self.retired = true
        self.stop()
        for task in Array(self.tasks.values) { await task.value }
        self.tasks.removeAll()
    }
}
