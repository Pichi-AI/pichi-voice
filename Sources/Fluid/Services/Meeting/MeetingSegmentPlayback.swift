import AVFoundation
import Combine
import Foundation

/// Only the expanded player observes the clock; transcript rows do not redraw every tick.
@MainActor
final class MeetingPlaybackProgress: ObservableObject {
    @Published var elapsed: Double = 0
    @Published var duration: Double = 0
    @Published var isPlaying = false
    /// The picture of what plays. It fills while the sound is being read.
    @Published var wave: MeetingSoundWave?
}

/// One player for the visible transcript. Never changes capture, speaker or persisted state.
@MainActor
final class MeetingSegmentPlayback: ObservableObject, PrivateProfileTransitionParticipant {
    @Published private(set) var activeSegmentID: MeetingTranscriptSegmentID?
    @Published private(set) var isLoading = false
    /// The sound came to its end, so no paragraph plays any more. The player stays for whoever wants to hear a part again.
    @Published private(set) var hasEnded = false
    @Published private(set) var errorMessage: String?
    let progress = MeetingPlaybackProgress()
    /// Many times a second while a whole recording plays, for a text that marks each word as it is said.
    let moments = PassthroughSubject<Void, Never>()
    private var timeObserver: Any?
    private var momentObserver: Any?
    private var isSeeking = false
    private static let unavailable = "This audio chunk is unavailable. Its recording may have been deleted or its timing could not be verified."
    /// Grows with every jump to another moment.
    private(set) var seekRevision = 0
    private(set) var player: AVPlayer?
    #if os(macOS)
    @Published private(set) var windowVideo: MeetingWindowMovie.Status?

    /// A self-contained movie uses native controls and stays paused until the user presses Play.
    func prepareScreenRecording(in session: MeetingSession) async throws {
        self.stop()
        let requestID = self.requestID
        guard session.isScreenRecording == true, PrivateProfileStorage.isReadable(self.profile) else {
            throw MeetingSegmentPlaybackError.unavailable
        }
        let reading = MeetingAudioReading(session.id)
        defer { withExtendedLifetime(reading) {} }
        guard let source = try await self.store.loadExistingSource(id: session.id, expectedOwnership: session.profileOwnership ?? .guest),
              source.session.id == session.id, source.session.isScreenRecording == true,
              source.session.audioStorageMode == .retainedFiles, !source.session.isLocalContentConcealed,
              source.session.requiresEncryptedPersistence != true else { throw MeetingSegmentPlaybackError.unavailable }
        let url = try MeetingScreenHistory.movie(in: source.directory)
        let asset = MeetingScreenHistory.asset(at: url)
        guard try await asset.load(.isPlayable), try await !asset.loadTracks(withMediaType: .video).isEmpty else {
            throw MeetingSegmentPlaybackError.unavailable
        }
        try Task.checkCancellation()
        guard requestID == self.requestID, PrivateProfileStorage.isReadable(self.profile) else { throw CancellationError() }
        self.reading = reading
        self.activeSessionID = session.id
        self.activeOwnership = session.profileOwnership
        self.player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        self.windowVideo = .completed
    }

    func hasWindowVideo(in session: MeetingSession) async -> Bool {
        guard PrivateProfileStorage.isReadable(self.profile), session.audioStorageMode == .retainedFiles,
              session.requiresEncryptedPersistence != true, session.maskSavedVoices != true,
              session.piiRedactionEnabled != true, session.retention.meetingDeletedAt == nil else { return false }
        let lease = MeetingAudioReading(session.id)
        defer { withExtendedLifetime(lease) {} }
        guard let directory = try? await store.existingSessionDirectory(for: session.id, expectedOwnership: session.profileOwnership ?? .guest)
        else { return false }
        let available = await MeetingWindowMovie.exists(in: directory)
        return available && !Task.isCancelled && PrivateProfileStorage.isReadable(self.profile)
    }

    func playWindowVideo(in session: MeetingSession, places: [MeetingSegmentPlaybackPlan.Place]) {
        guard session.retention.audioDeletedAt == nil, let track = MeetingAudioExporter.audibleTracks(of: session).first else { return }
        // A recording with no recognized words still has a transport.
        let timeline = places.isEmpty ? [.init(segmentID: session.id, start: 0)] : places
        self.play(session: session, trackID: track.id, places: timeline, from: .init(position: 0))
    }
    #endif
    private var loadTask: Task<Void, Never>?
    private var waveTask: Task<Void, Never>?
    private var wordTask: Task<Void, Never>?
    private var finishing: [UUID: Task<Void, Never>] = [:]
    /// The last picture that was read to its end, so that playing the same again shows it at once.
    private var lastWave: (sound: PlayedSound, wave: MeetingSoundWave)?
    private struct PlayedSound: Equatable {
        /// No paragraph stands for the whole recording, which sounds the same whichever word began it.
        let session: MeetingSessionID, segments: [MeetingTranscriptSegmentID]
        let stretches: [MeetingSegmentPlaybackPlan.Stretch], duration: Double
    }

    private var endObserver: NSObjectProtocol?
    private var failureObserver: NSObjectProtocol?
    private var statusObserver: NSKeyValueObservation?
    private var pauseObserver: NSKeyValueObservation?
    private var requestID = UUID()
    private var activeSegmentIDs: [MeetingTranscriptSegmentID] = []
    /// Set while a whole track plays rather than a paragraph. Then the times are the recording's own.
    private var activeTrackID: UUID?
    /// The tracks of a whole recording as the player has them.
    private var soundTracks: [UUID: CMPersistentTrackID] = [:]
    private(set) var activeSessionID: MeetingSessionID?
    private var timeline = MeetingSegmentPlaybackPlan.Timeline([])
    private var activeOwnership: MeetingProfileOwnership?
    /// Where the sound that plays stands in the recording. Time without sound is left out of what plays.
    private var stretches: [MeetingSegmentPlaybackPlan.Stretch] = []
    /// Where playback begins once the sound is loaded; nil begins at the start.
    private var firstPosition: Double?
    /// The silence before this moment is passed over when playback begins there.
    private var firstSoundLimit: Double?
    /// Pichi: the clicked word has no time of its own, so the sound began near it.
    @Published private(set) var isApproximate = false
    /// The files being played stay where they are until playback stops.
    private var reading: MeetingAudioReading?
    private let profile = PrivateProfileStorage.current
    private let store: any MeetingSessionStoring
    private let audioSession: any MeetingPlaybackAudioSessionControlling

    typealias SoundStart = @MainActor (AVAsset, CMPersistentTrackID?, Double, Double) async -> Double
    private let soundStart: SoundStart

    init(store: any MeetingSessionStoring = MeetingSessionStore.shared,
         audioSession: (any MeetingPlaybackAudioSessionControlling)? = nil,
         soundStart: @escaping SoundStart = { await MeetingSoundStart.find(in: $0, track: $1, from: $2, to: $3) }) {
        self.store = store
        self.soundStart = soundStart
        self.audioSession = audioSession ?? MeetingPlaybackAudioSession()
        PrivateProfileService.shared.register(self)
    }

    func prepareForPrivateProfileTransition() async throws {
        self.stop()
        self.lastWave = nil
        for task in Array(self.finishing.values) { await task.value }
    }

    /// Closing the player never waits on disk. Keep both the source and its transition participant
    /// alive until the cancelled readers finish, even if the page has already gone away.
    private func cancelReads(_ tasks: Task<Void, Never>?...) {
        let pending = tasks.compactMap { $0 }
        guard !pending.isEmpty else { return }
        for task in pending { task.cancel() }
        let id = UUID()
        self.finishing[id] = Task { [reading] in
            for task in pending { await task.value }
            withExtendedLifetime(reading) {}
            self.finishing[id] = nil
        }
    }

    func toggle(sessionID: MeetingSessionID, segmentID: MeetingTranscriptSegmentID) {
        self.toggle(sessionID: sessionID, segmentIDs: [segmentID])
    }

    /// UI actions pin the source actually displayed before the first asynchronous lookup.
    func toggle(session: MeetingSession, segmentIDs: [MeetingTranscriptSegmentID]) {
        self.toggle(sessionID: session.id, segmentIDs: segmentIDs,
                    expectedOwnership: session.profileOwnership ?? .guest, shown: session)
    }

    /// Plays a recording from a moment to its end, or goes there when it plays already. The place being said
    /// is the active one, so it changes while the sound goes on. `trackID` is where the word at that moment was
    /// recorded, and `segmentID` its paragraph, for the case that somebody else speaks at the same time.
    func play(session: MeetingSession, trackID: UUID, places: [MeetingSegmentPlaybackPlan.Place], from start: MeetingSegmentPlaybackPlan.Start,
              in segmentID: MeetingTranscriptSegmentID? = nil, isApproximate: Bool = false) {
        // The end of a word whose place is a guess bounds nothing.
        let position = start.position, soundLimit = isApproximate ? nil : start.soundLimit
        guard PrivateProfileStorage.isReadable(self.profile), !places.isEmpty else { return }
        let ownership = session.profileOwnership ?? .guest
        defer { if self.isWholeRecording, self.isApproximate != isApproximate { self.isApproximate = isApproximate } }
        if self.activeSessionID == session.id, self.isWholeRecording, self.activeOwnership == ownership {
            self.activeTrackID = trackID
            self.timeline = .init(places)
            if let segmentID, segmentID != self.activeSegmentID { self.activeSegmentID = segmentID }
            (self.firstPosition, self.firstSoundLimit) = (position, soundLimit)
            if self.isLoading { self.showPlace(at: position) } else { self.start() }
            return
        }
        self.stop()
        self.activeTrackID = trackID
        self.timeline = .init(places)
        self.activeSegmentID = segmentID
        (self.firstPosition, self.firstSoundLimit) = (position, soundLimit)
        self.showPlace(at: position)
        self.load(sessionID: session.id, expectedOwnership: ownership)
    }

    /// The paragraphs of the text changed while the sound goes on.
    func show(places: [MeetingSegmentPlaybackPlan.Place], of sessionID: MeetingSessionID) {
        guard self.isWholeRecording, self.activeSessionID == sessionID, !places.isEmpty, places != self.timeline.places else { return }
        self.timeline = .init(places)
        if let position { self.showPlace(at: position) }
    }

    var isWholeRecording: Bool { self.activeTrackID != nil }

    /// How long the player has something to play.
    private var playable: Double {
        self.isWholeRecording ? self.stretches.last.map { $0.elapsed + $0.duration } ?? 0 : self.progress.duration
    }

    /// The moment of the recording being played, in its own seconds.
    var position: Double? {
        guard self.activeSegmentID != nil else { return nil }
        if self.isLoading { return self.firstPosition }
        if self.isWholeRecording {
            guard self.progress.isPlaying, !self.isSeeking, let now = self.player?.currentTime().seconds, now.isFinite else { return self.progress.elapsed }
            return min(self.shown(max(0, now)), self.progress.duration)
        }
        return MeetingSegmentPlaybackPlan.position(at: self.progress.elapsed, in: self.stretches)
    }

    /// The player leaves time without sound out. What is shown of a whole recording keeps it.
    private func shown(_ seconds: Double) -> Double {
        self.isWholeRecording ? MeetingSegmentPlaybackPlan.position(at: seconds, in: self.stretches) ?? 0 : seconds
    }

    private func played(_ shown: Double) -> Double {
        self.isWholeRecording ? MeetingSegmentPlaybackPlan.elapsed(at: shown, in: self.stretches) : shown
    }

    private func show(_ elapsed: Double) {
        self.progress.elapsed = elapsed
        if self.isWholeRecording { self.showPlace(at: elapsed) }
    }

    private func showPlace(at position: Double) {
        let id = self.timeline.place(at: position, keeping: self.activeSegmentID)
        guard id != self.activeSegmentID else { return }
        self.activeSegmentID = id
        // The words of the next paragraph are where they are said.
        if self.isApproximate { self.isApproximate = false }
    }

    /// Read the requested paragraph from fresh canonical data before resolving audio. The first
    /// member remains the playback identity; the verified mapping covers the paragraph's range.
    func toggle(sessionID: MeetingSessionID, segmentIDs: [MeetingTranscriptSegmentID]) {
        self.toggle(sessionID: sessionID, segmentIDs: segmentIDs, expectedOwnership: .init(profile: self.profile))
    }

    /// Pichi: plays the paragraph from a word of it. `seconds` counts in the time of the meeting.
    /// The next word of the same paragraph needs no loading.
    func play(session: MeetingSession, segmentIDs: [MeetingTranscriptSegmentID], from seconds: Double, isApproximate: Bool) {
        let ownership = session.profileOwnership ?? .guest
        if self.activeSegmentIDs != segmentIDs || self.activeOwnership != ownership {
            self.toggle(sessionID: session.id, segmentIDs: segmentIDs, expectedOwnership: ownership, shown: session)
        }
        guard self.activeSegmentIDs == segmentIDs else { return }
        self.firstPosition = seconds
        if self.isApproximate != isApproximate { self.isApproximate = isApproximate }
        if !self.isLoading { self.start() }
    }

    /// Pichi: pauses or goes on, and answers whether it did. A sound that has not begun yet does not begin any more.
    func setPaused(_ isPaused: Bool) -> Bool {
        if self.isLoading {
            if isPaused { self.stop() }
            return isPaused
        }
        guard self.player != nil, self.progress.isPlaying == isPaused,
              isPaused || self.progress.elapsed < self.progress.duration - 0.05 else { return false }
        self.togglePause()
        return true
    }

    /// Pichi: corrected words and names leave their sound as it is. Another transcript has other words.
    func stopIfReplaced(in session: MeetingSession) {
        guard self.activeSegmentID != nil else { return }
        let segments = Set(session.transcriptSegments.map(\.id)), shown = self.isWholeRecording ? self.timeline.places.map(\.segmentID) : self.activeSegmentIDs
        if !shown.allSatisfy(segments.contains) { self.stop() }
    }

    private func toggle(sessionID: MeetingSessionID, segmentIDs: [MeetingTranscriptSegmentID], expectedOwnership: MeetingProfileOwnership,
                        shown: MeetingSession? = nil) {
        guard PrivateProfileStorage.isReadable(profile) else { return }
        guard let segmentID = segmentIDs.first else { return }
        let wasActive = self.activeSegmentID == segmentID && self.activeSegmentIDs == segmentIDs
            && self.activeOwnership == expectedOwnership
        if wasActive {
            self.togglePause()
            return
        }
        self.stop()
        self.activeSegmentID = segmentID
        self.activeSegmentIDs = segmentIDs
        self.load(sessionID: sessionID, expectedOwnership: expectedOwnership, shown: shown)
    }

    private func load(sessionID: MeetingSessionID, expectedOwnership: MeetingProfileOwnership, shown: MeetingSession? = nil) {
        let segmentIDs = self.activeSegmentIDs, trackID = self.activeTrackID
        self.activeSessionID = sessionID
        self.activeOwnership = expectedOwnership
        self.isLoading = true
        self.reading = MeetingAudioReading(sessionID)
        let requestID = self.requestID
        let store = self.store
        self.loadTask = Task { [weak self] in
            do {
                try Task.checkCancellation()
                guard let source = try await store.loadExistingSource(id: sessionID,
                    expectedOwnership: expectedOwnership)
                else { throw MeetingSegmentPlaybackError.unavailable }
                try Task.checkCancellation()
                let session = source.session, directory = source.directory
                // Finding a paragraph reads the whole transcript, outside the main actor.
                let sound: MeetingPlaybackSound
                if trackID != nil {
                    sound = try await Self.wholeRecording(of: session, directory: directory)
                } else {
                    let segment = try await MeetingSegmentPlaybackPlan.prepare {
                        try MeetingSegmentPlaybackPlan.segmentRange(in: session, segmentIDs: segmentIDs, shown: shown)
                    }
                    sound = try await Self.paragraph(of: session, segment: segment, directory: directory)
                }
                #if os(macOS)
                var video: MeetingWindowMovie.Status?
                if session.audioStorageMode == .retainedFiles, session.requiresEncryptedPersistence != true,
                   session.retention.audioDeletedAt == nil, !session.isLocalContentConcealed {
                    video = await MeetingWindowMovie.attach(in: session, directory: directory, to: sound.composition, stretches: sound.stretches)
                }
                #endif
                try Task.checkCancellation()
                guard let self, self.requestID == requestID, PrivateProfileStorage.isReadable(self.profile) else { return }
                defer { self.loadTask = nil }
                let item = AVPlayerItem(asset: sound.composition)
                item.audioMix = sound.mix
                let player = AVPlayer(playerItem: item)
                self.player = player
                #if os(macOS)
                self.windowVideo = video
                #endif
                self.stretches = sound.stretches
                self.soundTracks = sound.tracks
                // The end of a recording whose last sound is gone stays on the slider.
                self.progress.duration = trackID == nil ? sound.composition.duration.seconds : max(sound.end, self.shown(self.playable))
                self.isLoading = false
                self.timeObserver = player.addPeriodicTimeObserver(
                    forInterval: CMTime(seconds: 0.2, preferredTimescale: 600), queue: .main
                ) { [weak self] time in
                    Task { @MainActor [weak self] in
                        guard let self, self.requestID == requestID, self.progress.isPlaying, !self.isSeeking,
                              time.seconds.isFinite else { return }
                        // This arrives a moment later than it was sent, and the text has gone on meanwhile.
                        self.show(self.isWholeRecording ? self.position ?? 0 : min(max(0, time.seconds), self.progress.duration))
                    }
                }
                if trackID != nil {
                    self.momentObserver = player.addPeriodicTimeObserver(
                        forInterval: CMTime(value: 1, timescale: 30), queue: .main
                    ) { [weak self] _ in
                        MainActor.assumeIsolated {
                            guard let self, self.requestID == requestID, self.progress.isPlaying, !self.isSeeking else { return }
                            if let position = self.position { self.showPlace(at: position) }
                            self.moments.send()
                        }
                    }
                }
                self.endObserver = NotificationCenter.default.addObserver(
                    forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, self.requestID == requestID else { return }
                        guard !self.isSeeking else { return }
                        self.player?.pause()
                        self.progress.isPlaying = false
                        self.audioSession.deactivate()
                        self.show(self.progress.duration)
                        self.hasEnded = true
                    }
                }
                self.failureObserver = NotificationCenter.default.addObserver(
                    forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, self.requestID == requestID else { return }
                        self.stop()
                        self.errorMessage = "This audio chunk could not be played."
                    }
                }
                self.statusObserver = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                    guard item.status == .failed else { return }
                    Task { @MainActor [weak self] in
                        guard let self, self.requestID == requestID else { return }
                        self.stop()
                        self.errorMessage = "This audio chunk could not be played."
                    }
                }
                // A call, Siri or unplugged headphones pause the player without anybody asking for it here.
                self.pauseObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
                    Task { @MainActor [weak self] in
                        guard let self, self.requestID == requestID, let player = self.player else { return }
                        // While the page shows a pause, nothing may sound.
                        guard self.progress.isPlaying else {
                            if player.rate != 0 { player.pause() }
                            return
                        }
                        guard !self.isSeeking, Self.isPaused(player.timeControlStatus, rate: player.rate) else { return }
                        self.keepMoment()
                        self.progress.isPlaying = false
                        self.audioSession.deactivate()
                    }
                }
                self.start()
                self.readWave(of: sound.composition, sessionID: sessionID)
            } catch {
                guard let self, !Task.isCancelled, self.requestID == requestID else { return }
                self.stop()
                self.errorMessage = Self.unavailable
            }
        }
    }

    private func readWave(of sound: AVAsset, sessionID: MeetingSessionID) {
        guard self.player != nil else { return }
        let stretches = self.stretches, duration = self.progress.duration, requestID = self.requestID
        let played = PlayedSound(session: sessionID, segments: self.isWholeRecording ? [] : self.activeSegmentIDs, stretches: stretches, duration: duration)
        if let last = self.lastWave, last.sound == played {
            self.progress.wave = last.wave
            return
        }
        // A paragraph shows its sound without the time that was not recorded, as its slider does.
        let shown = self.isWholeRecording ? stretches : stretches.map { .init(position: $0.elapsed, elapsed: $0.elapsed, duration: $0.duration) }
        self.waveTask = Task.detached(priority: .utility) { [weak self] in
            // Without the picture everything else goes on.
            guard let wave = try? await MeetingSoundWave.read(sound, stretches: shown, duration: duration, show: { wave in
                await self?.show(wave, for: requestID)
            }) else { return }
            await self?.show(wave, for: requestID, of: played)
        }
    }

    private func show(_ wave: MeetingSoundWave, for requestID: UUID, of sound: PlayedSound? = nil) {
        guard self.requestID == requestID else { return }
        self.progress.wave = wave
        // What could not be read this time, perhaps because the app was hidden, is read again the next time.
        if let sound, wave.isComplete { self.lastWave = (sound, wave) }
    }

    func togglePause() {
        guard let player, !self.isLoading else { return }
        if self.progress.isPlaying {
            player.pause()
            self.keepMoment()
            self.progress.isPlaying = false
            self.audioSession.deactivate()
        } else {
            guard self.activateAudioSession() else { return }
            self.progress.isPlaying = true
            if self.progress.elapsed >= self.progress.duration - 0.05 {
                self.seek(to: 0)
            } else if !self.isSeeking {
                player.play()
            }
        }
    }

    /// The clock on the page is a little behind the sound. A pause may not lead the text back to the word before.
    private func keepMoment() {
        if self.isWholeRecording, let position { self.show(position) }
    }

    /// Right after `play()` the player can still name its old status for a moment. Its rate is never late.
    nonisolated static func isPaused(_ status: AVPlayer.TimeControlStatus, rate: Float) -> Bool {
        status == .paused && rate == 0
    }

    private func activateAudioSession() -> Bool {
        do { try self.audioSession.activate(); return true }
        catch {
            self.stop()
            self.errorMessage = "This audio chunk could not be played."
            return false
        }
    }

    /// Begins at the moment that was asked for, or goes on.
    private func start() {
        let position = self.firstPosition
        if self.hasEnded { self.hasEnded = false }
        if let trackID = self.activeTrackID, let position, self.played(position) >= self.playable || self.soundTracks[trackID] == nil {
            self.stop()
            self.errorMessage = Self.unavailable
            return
        }
        guard self.progress.isPlaying || self.activateAudioSession() else { return }
        self.progress.isPlaying = true
        if let position, self.isWholeRecording, let limit = self.firstSoundLimit {
            self.begin(at: position, soundBefore: limit)
        } else if let position {
            self.seek(to: self.isWholeRecording ? position : MeetingSegmentPlaybackPlan.elapsed(at: position, in: self.stretches))
            self.firstPosition = nil
        } else {
            self.player?.play()
        }
    }

    /// Goes on from the first sound after a moment. The moment shows at once, looking for the sound takes a little.
    private func begin(at position: Double, soundBefore limit: Double) {
        (self.firstPosition, self.firstSoundLimit) = (nil, nil)
        guard let asset = self.player?.currentItem?.asset else { return self.seek(to: position) }
        self.seekRevision += 1
        let revision = self.seekRevision, requestID = self.requestID
        // Somebody else may speak through the silence before the word.
        let track = self.activeTrackID.flatMap { self.soundTracks[$0] }
        let start = self.played(position), end = self.played(limit)
        self.isSeeking = true
        self.show(position)
        self.player?.pause()
        self.cancelReads(self.wordTask)
        self.wordTask = Task { [weak self, soundStart] in
            guard !Task.isCancelled else { return }
            let sound = await soundStart(asset, track, start, end)
            guard let self, !Task.isCancelled, self.requestID == requestID, self.seekRevision == revision else { return }
            self.wordTask = nil
            self.seek(to: self.shown(sound))
        }
    }

    func seek(to seconds: Double) {
        guard let player, seconds.isFinite, self.progress.duration > 0 else { return }
        self.cancelReads(self.wordTask)
        self.wordTask = nil
        if self.isApproximate, self.firstPosition == nil { self.isApproximate = false }
        self.seekRevision += 1
        let revision = self.seekRevision
        let requestID = self.requestID
        let position = self.played(min(max(0, seconds), self.progress.duration))
        // Two sums of the same pieces can differ in the last digit.
        let isEnd = position >= self.playable - 0.001
        self.isSeeking = true
        if self.hasEnded { self.hasEnded = false }
        self.show(isEnd ? self.progress.duration : self.shown(position))
        player.pause()
        player.seek(to: CMTime(seconds: position, preferredTimescale: 48_000), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, self.requestID == requestID, self.seekRevision == revision else { return }
                self.isSeeking = false
                if finished, self.progress.isPlaying, !isEnd {
                    self.player?.play()
                } else if isEnd || !finished {
                    self.progress.isPlaying = false
                    self.audioSession.deactivate()
                    if isEnd { self.hasEnded = true }
                }
            }
        }
    }

    func skip(by seconds: Double) {
        let target = self.played(self.progress.elapsed) + seconds
        self.seek(to: target >= self.playable ? self.progress.duration : self.shown(target))
    }

    func stop() {
        self.requestID = UUID()
        self.errorMessage = nil
        if self.hasEnded { self.hasEnded = false }
        self.activeOwnership = nil
        self.cancelReads(self.loadTask, self.waveTask, self.wordTask)
        self.loadTask = nil
        self.waveTask = nil
        self.wordTask = nil
        self.player?.pause()
        self.player?.currentItem?.cancelPendingSeeks()
        self.audioSession.deactivate()
        if let timeObserver { self.player?.removeTimeObserver(timeObserver) }
        self.timeObserver = nil
        if let momentObserver { self.player?.removeTimeObserver(momentObserver) }
        self.momentObserver = nil
        self.isSeeking = false
        self.seekRevision += 1
        self.progress.isPlaying = false
        self.progress.elapsed = 0
        self.progress.duration = 0
        self.progress.wave = nil
        self.statusObserver = nil
        self.pauseObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        self.endObserver = nil
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
        self.failureObserver = nil
        self.player?.replaceCurrentItem(with: nil)
        self.player = nil
        #if os(macOS)
        self.windowVideo = nil
        #endif
        self.reading = nil
        self.activeSegmentID = nil
        self.activeSegmentIDs = []
        self.activeTrackID = nil
        self.soundTracks = [:]
        self.activeSessionID = nil
        self.timeline = .init([])
        self.stretches = []
        (self.firstPosition, self.firstSoundLimit) = (nil, nil)
        self.isApproximate = false
        self.isLoading = false
    }

    nonisolated static func composition(
        session: MeetingSession, segment: MeetingTranscriptSegment, directory: URL, skippingUnreadable: Bool
    ) async throws -> (AVMutableComposition, [MeetingSegmentPlaybackPlan.Stretch]) {
        // Sidecar verification and path resolution are disk work, outside the main actor.
        let plan = try await MeetingSegmentPlaybackPlan.prepare {
            try MeetingSegmentPlaybackPlan.slices(session: session, segment: segment, directory: directory,
                                                  skippingUnreadable: skippingUnreadable)
        }
        try Task.checkCancellation()
        let sounds = try await Self.sounds(of: plan.map(\.source), skippingUnreadable: skippingUnreadable)
        let composition = AVMutableComposition()
        guard let output = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw MeetingSegmentPlaybackError.unavailable }
        var cursor = CMTime.zero, stretches: [MeetingSegmentPlaybackPlan.Stretch] = []
        for slice in plan {
            try Task.checkCancellation()
            guard let sound = sounds[slice.source] else { continue }
            let range = CMTimeRange(
                start: CMTime(seconds: slice.start, preferredTimescale: 48_000),
                duration: CMTime(seconds: slice.end - slice.start, preferredTimescale: 48_000)
            )
            do { try output.insertTimeRange(range, of: sound.track, at: cursor) } catch {
                guard skippingUnreadable else { throw error }
                continue
            }
            stretches.append(.init(position: slice.position, elapsed: cursor.seconds, duration: range.duration.seconds))
            cursor = CMTimeAdd(cursor, range.duration)
        }
        guard !stretches.isEmpty else { throw MeetingSegmentPlaybackError.unavailable }
        return (composition, stretches)
    }

    /// A track is only good as long as its file is held.
    nonisolated struct Sound: @unchecked Sendable {
        let asset: AVURLAsset
        let track: AVAssetTrack
    }

    /// A long recording of an earlier version has a file for every minute, so several are opened at a time.
    nonisolated static func sounds(of sources: [MeetingSegmentPlaybackPlan.Source],
                                   skippingUnreadable: Bool) async throws -> [MeetingSegmentPlaybackPlan.Source: Sound] {
        var waiting = Array(Set(sources))[...], sounds: [MeetingSegmentPlaybackPlan.Source: Sound] = [:]
        try await withThrowingTaskGroup(of: (MeetingSegmentPlaybackPlan.Source, Sound?).self) { group in
            func open() {
                guard let source = waiting.popFirst() else { return }
                group.addTask {
                    do { return (source, try await Self.sound(of: source)) } catch {
                        // One lost minute does not take the rest of the recording with it.
                        guard skippingUnreadable, !Task.isCancelled else { throw error }
                        return (source, nil)
                    }
                }
            }
            for _ in 0..<8 { open() }
            while let (source, sound) = try await group.next() {
                sounds[source] = sound
                open()
            }
        }
        return sounds
    }

    private nonisolated static func sound(of source: MeetingSegmentPlaybackPlan.Source) async throws -> Sound {
        let asset = AVURLAsset(url: source.url)
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            asset.cancelLoading()
        }
        defer { deadline.cancel() }
        let tracks = try await withTaskCancellationHandler {
            try await asset.loadTracks(withMediaType: .audio)
        } onCancel: { asset.cancelLoading() }
        guard let track = tracks.first(where: { source.track == nil || $0.trackID == source.track }) else { throw MeetingSegmentPlaybackError.unavailable }
        return Sound(asset: asset, track: track)
    }
}

nonisolated enum MeetingSegmentPlaybackError: Error {
    case unavailable
}

nonisolated enum MeetingSegmentPlaybackPlan {
    /// Run disk and transcript work off the main actor in the caller's task, including its cancellation.
    @concurrent static func prepare<Value: Sendable>(_ work: @Sendable () throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        let value = try work()
        try Task.checkCancellation()
        return value
    }

    /// A file, and which of its tracks where it holds several sources.
    struct Source: Hashable {
        let url: URL
        let track: CMPersistentTrackID?
    }

    struct Slice: Equatable {
        let source: Source
        let start: Double
        let end: Double
        /// Where it begins in the recording.
        let position: Double
        /// How long it lasts there. The clock of a microphone runs a little faster or slower than the one of the recording.
        let duration: Double
    }

    /// A piece of sound as it plays: where it begins in the recording and after how many seconds of playing.
    struct Stretch: Equatable {
        let position: Double
        let elapsed: Double
        let duration: Double
    }

    /// A paragraph of the text and the moment from which it is the one being said.
    struct Place: Equatable {
        let segmentID: MeetingTranscriptSegmentID
        let start: Double
        /// Nil where a paragraph lasts until the next one begins.
        var end: Double?
    }

    /// Where to begin so that a word is heard whole.
    struct Start: Equatable {
        let position: Double
        /// The word may be preceded by silence, which is left out up to this moment.
        var soundLimit: Double?
    }

    /// Recognition names a word a moment after it begins, so the sound starts a little earlier.
    static let lead = 0.1

    /// Models notice the end of a word when it is said. The beginning of a word after a pause they can put anywhere in
    /// that pause, seconds too early. A word cannot last longer than its letters take, so its start is counted from its end.
    static func start(of word: MeetingTranscriptSegment, after previous: MeetingTranscriptSegment?) -> Start {
        let start = word.start.seconds - self.lead, end = word.end.seconds
        let text = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.contains(where: \.isWhitespace) else { return Start(position: start) }
        let position = max(start, end - self.longest(text)), isAfterPause = previous.map { word.start.seconds - $0.end.seconds > 0.3 } ?? true
        return Start(position: position, soundLimit: position > start || isAfterPause ? end : nil)
    }

    /// Even a slow voice says a word faster. Numbers, signs and abbreviations are longer than they look.
    private static func longest(_ word: String) -> Double {
        let isCapital = word.filter(\.isUppercase).count > 1, isShortened = !word.lowercased().contains { "аеёиоуыэюяaeiouy".contains($0) }
        let letters = word.reduce(0) { letters, sign in
            if sign.isNumber { return letters + 6 }
            if sign.isLetter { return letters + (isShortened ? 5 : isCapital && sign.isUppercase ? 3 : 1) }
            return letters + ("%‰№°".contains(sign) || sign.isCurrencySymbol || sign.isMathSymbol ? 12 : 0)
        }
        return Double(letters) * 0.08 + 0.25
    }

    /// Everything a track holds, also where nothing was recognized.
    static func wholeTrack(_ trackID: UUID, of session: MeetingSession) throws -> MeetingTranscriptSegment {
        guard let end = session.audioTracks.first(where: { $0.id == trackID })?.chunks.lazy.map(\.presentationEnd.seconds).max() else {
            throw MeetingSegmentPlaybackError.unavailable
        }
        let duration = end - MeetingAnalysisManifest.presentationOrigin(of: session)
        return MeetingTranscriptSegment(
            id: UUID(), start: .init(value: 0, timescale: 1), end: .init(value: Int64((duration * 48_000).rounded(.up)), timescale: 48_000),
            sourceTrackID: trackID, speakerID: nil, text: "", revision: 0, status: .final, overlap: .none, completeness: .complete
        )
    }

    static func position(at elapsed: Double, in stretches: [Stretch]) -> Double? {
        guard !stretches.isEmpty else { return nil }
        // The composition cursor only moves forwards. At a shared boundary the later piece wins.
        var lower = 0, upper = stretches.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if stretches[middle].elapsed <= elapsed { lower = middle + 1 } else { upper = middle }
        }
        let stretch = stretches[max(0, lower - 1)]
        return stretch.position + min(max(0, elapsed - stretch.elapsed), stretch.duration)
    }

    /// A moment without sound plays from the next one that has it.
    static func elapsed(at position: Double, in stretches: [Stretch]) -> Double {
        guard let stretch = stretches.first(where: { position < $0.position + $0.duration }) else {
            return stretches.last.map { $0.elapsed + $0.duration } ?? 0
        }
        return stretch.elapsed + max(0, position - stretch.position)
    }

    /// Pichi: the page has grouped the words it shows into paragraphs. While the stored words are the same, that need not
    /// be done again for each click, which took most of the wait for the sound of a long meeting.
    static func segmentRange(in session: MeetingSession, segmentIDs: [MeetingTranscriptSegmentID],
                             shown: MeetingSession?) throws -> MeetingTranscriptSegment {
        let ids = Set(segmentIDs), members = session.transcriptSegments.filter { ids.contains($0.id) }
        guard segmentIDs.count > 1, members.count == segmentIDs.count, shown?.transcriptSegments == session.transcriptSegments,
              var interval = members.first(where: { $0.id == segmentIDs[0] }),
              members.allSatisfy({ $0.sourceTrackID == interval.sourceTrackID }) else {
            return try self.segmentRange(in: session, segmentIDs: segmentIDs)
        }
        interval.end = members.map(\.end).max() ?? interval.end
        return interval
    }

    /// A transient interval only. Do not rewrite or persist grouped transcript members.
    /// Recomposition refuses stale membership, reordered IDs or a changed attribution boundary.
    static func segmentRange(in session: MeetingSession, segmentIDs: [MeetingTranscriptSegmentID]) throws -> MeetingTranscriptSegment {
        guard !segmentIDs.isEmpty, Set(segmentIDs).count == segmentIDs.count else {
            throw MeetingSegmentPlaybackError.unavailable
        }
        if segmentIDs.count == 1 {
            guard let segment = session.transcriptSegments.first(where: { $0.id == segmentIDs[0] }) else {
                throw MeetingSegmentPlaybackError.unavailable
            }
            return segment
        }
        let ordered = session.transcriptSegments.filter { !$0.isEcho }.enumerated().sorted {
            ($0.element.start, $0.element.end, $0.offset) < ($1.element.start, $1.element.end, $1.offset)
        }.map(\.element)
        guard let paragraph = MeetingTranscriptExporter.displayParagraphs(for: ordered, in: session)
            .first(where: { $0.segments.map(\.id) == segmentIDs }) else {
            throw MeetingSegmentPlaybackError.unavailable
        }
        var interval = paragraph.firstSegment
        interval.end = paragraph.segments.map(\.end).max() ?? interval.end
        return interval
    }

    /// A paragraph is refused when any of its sound cannot be verified. A whole recording leaves that part out.
    static func slices(session: MeetingSession, segment: MeetingTranscriptSegment, directory: URL,
                       skippingUnreadable: Bool = false) throws -> [Slice] {
        try self.slices(session: session, segment: segment, manifest: self.manifest(of: session, in: directory), directory: directory,
                        skippingUnreadable: skippingUnreadable)
    }

    /// What a finished transcription has checked of the sound, nil without one.
    static func manifest(of session: MeetingSession, in directory: URL) throws -> MeetingAnalysisManifest? {
        guard let reference = session.resultSidecarReference else { return nil }
        guard session.transcriptTimeDomain == .meetingRelative,
              let attempt = session.processingAttempts.last(where: {
                  MeetingResultSidecarStore.fileName(for: $0.id) == reference.fileName
              }), let backendID = attempt.backendID
        else { throw MeetingSegmentPlaybackError.unavailable }
        return try MeetingResultSidecarStore(sessionDirectory: directory).read(
            expectedAttemptID: attempt.id, expectedBackendID: MeetingBackendID(rawValue: backendID), reference: reference
        ).analysisManifest
    }

    static func slices(session: MeetingSession, segment: MeetingTranscriptSegment, manifest: MeetingAnalysisManifest?, directory: URL,
                       skippingUnreadable: Bool) throws -> [Slice] {
        guard session.retention.audioDeletedAt == nil,
              segment.start.seconds.isFinite, segment.end.seconds.isFinite,
              segment.end > segment.start
        else { throw MeetingSegmentPlaybackError.unavailable }
        if let manifest {
            let usesClock = session.timebase.recordingTimePolicy == .hostMonotonicV1
            if usesClock {
                guard abs(manifest.presentationOriginSeconds - MeetingAnalysisManifest.presentationOrigin(of: session))
                    <= MeetingAnalysisManifestSchema.mappingToleranceSeconds else { throw MeetingSegmentPlaybackError.unavailable }
            }
            let trackChunks = session.audioTracks.lazy.filter { $0.id == segment.sourceTrackID }.flatMap(\.chunks)
            var chunks: [MeetingAudioChunkID: MeetingAudioChunk] = [:]
            var compactPaths: [MeetingAudioChunkID: String] = [:]
            for chunk in trackChunks {
                try Task.checkCancellation()
                if usesClock, chunks[chunk.id] == nil { chunks[chunk.id] = chunk }
                if let compact = chunk.compactAudio, compactPaths[chunk.id] == nil { compactPaths[chunk.id] = compact.relativeFilePath }
            }
            var checked: [MeetingAudioChunkID: MeetingHostClockMapping.PlaybackChunk] = [:]
            // Join the arrays without copying the analysis evidence of every voice into a new array.
            return try self.slices(
                segment: segment,
                spans: manifest.tracks.map(\.spans).joined(),
                directory: directory,
                compactPaths: compactPaths,
                skippingUnreadable: skippingUnreadable
            ) { span in
                guard usesClock else { return }
                let source: MeetingHostClockMapping.PlaybackChunk
                if let existing = checked[span.chunkID] {
                    source = existing
                } else {
                    guard let chunk = chunks[span.chunkID] else { throw MeetingSegmentPlaybackError.unavailable }
                    source = .init(trackID: span.trackID, chunk: chunk)
                    checked[span.chunkID] = source
                }
                try source.validate(span, origin: manifest.presentationOriginSeconds)
            }
        }
        if session.timebase.recordingTimePolicy == .hostMonotonicV1 {
            guard let track = session.audioTracks.first(where: { $0.id == segment.sourceTrackID }) else {
                throw MeetingSegmentPlaybackError.unavailable
            }
            let origin = MeetingAnalysisManifest.presentationOrigin(of: session)
            var slices: [Slice] = []
            for chunk in track.chunks.sorted(by: { $0.presentationStart < $1.presentationStart }) {
                guard chunk.presentationEnd.seconds - origin > segment.start.seconds,
                      chunk.presentationStart.seconds - origin < segment.end.seconds else { continue }
                do {
                    slices += try self.slices(segment: segment, chunk: chunk, origin: origin, directory: directory)
                } catch {
                    guard skippingUnreadable, !(error is CancellationError) else { throw error }
                }
            }
            guard !slices.isEmpty else { throw MeetingSegmentPlaybackError.unavailable }
            return slices
        }
        // Legacy transcripts use chunk-relative offsets. Refuse drift-corrected legacy audio
        // without a verified span mapping rather than silently playing the wrong words.
        guard let track = session.audioTracks.first(where: { $0.id == segment.sourceTrackID }), self.hasSteadyClock(track)
        else { throw MeetingSegmentPlaybackError.unavailable }
        let origin = MeetingAnalysisManifest.presentationOrigin(of: session)
        var slices: [Slice] = []
        for chunk in track.chunks.sorted(by: { $0.presentationStart < $1.presentationStart }) {
            let offset = chunk.presentationStart.seconds - origin
            let start = max(segment.start.seconds, offset)
            let end = min(segment.end.seconds, chunk.presentationEnd.seconds - origin)
            guard end > start, let sound = MeetingAudioExporter.sound(of: chunk, hostClock: false) else { continue }
            let (source, first) = try self.source(of: sound, in: directory)
            slices.append(Slice(source: source, start: first + start - offset, end: first + end - offset, position: start, duration: end - start))
        }
        guard !slices.isEmpty else { throw MeetingSegmentPlaybackError.unavailable }
        return slices
    }

    private static func slices(segment: MeetingTranscriptSegment, chunk: MeetingAudioChunk, origin: Double, directory: URL) throws -> [Slice] {
        let clock = try MeetingHostClockMapping(chunk: chunk)
        guard let sound = MeetingAudioExporter.sound(of: chunk, hostClock: true) else { throw MeetingSegmentPlaybackError.unavailable }
        let (source, first) = try self.source(of: sound, in: directory)
        return try clock.mapping.spans.compactMap { clockSpan in
            try Task.checkCancellation()
            let start = max(segment.start.seconds, clockSpan.hostStart.seconds - origin)
            let end = min(segment.end.seconds, clockSpan.hostEnd.seconds - origin)
            guard end > start else { return nil }
            guard let mapped = clock.piece(in: .init(start: start, end: end), origin: origin)
            else { throw MeetingSegmentPlaybackError.unavailable }
            return Slice(source: source, start: first + mapped.source.start, end: first + mapped.source.end, position: start, duration: end - start)
        }
    }

    static func slices<Spans: Collection>(
        segment: MeetingTranscriptSegment, spans: Spans, directory: URL,
        compactPaths: [MeetingAudioChunkID: String] = [:], skippingUnreadable: Bool = false,
        validate: (MeetingAnalysisSpan) throws -> Void = { _ in }
    ) throws -> [Slice] where Spans.Element == MeetingAnalysisSpan {
        // Always check every piece of this track, even outside a requested paragraph. Sort only
        // the indices we will play, and only when the manifest was not in presentation order.
        var selected: [Spans.Index] = []
        var latestStart = -Double.infinity, ordered = true
        let from = segment.start.seconds, until = segment.end.seconds
        for index in spans.indices {
            try Task.checkCancellation()
            let span = spans[index]
            guard span.trackID == segment.sourceTrackID else { continue }
            do { try validate(span) } catch {
                guard skippingUnreadable, !(error is CancellationError) else { throw error }
                continue
            }
            let interval = span.presentationInterval
            guard min(until, interval.end) > max(from, interval.start) else { continue }
            if interval.start < latestStart { ordered = false }
            latestStart = interval.start
            selected.append(index)
        }
        if !ordered {
            try selected.sort {
                try Task.checkCancellation()
                return spans[$0].presentationInterval.start < spans[$1].presentationInterval.start
            }
        }
        var slices: [Slice] = []
        slices.reserveCapacity(selected.count)
        // Adjacent pieces usually refer to the same file and frame range. Resolving a recording
        // opens its container, so reuse just that exact location for this plan.
        var previous: (sound: MeetingStoredSound, location: (Source, first: Double))?
        for index in selected {
            try Task.checkCancellation()
            let span = spans[index]
            let start = max(from, span.presentationInterval.start)
            let end = min(until, span.presentationInterval.end)
            do {
                let rate = span.presentationMapping.rateRatio
                guard rate.isFinite, rate > 0 else { throw MeetingSegmentPlaybackError.unavailable }
                let sourceStart = span.sourceLocalInterval.start + (start - span.presentationInterval.start) / rate
                let sourceEnd = min(span.sourceLocalInterval.end, span.sourceLocalInterval.start + (end - span.presentationInterval.start) / rate)
                guard sourceStart.isFinite, sourceEnd.isFinite, sourceStart >= 0, sourceEnd > sourceStart else {
                    throw MeetingSegmentPlaybackError.unavailable
                }
                let sound = compactPaths[span.chunkID].map { MeetingStoredSound(path: $0, byteCount: 0, sha256: "") } ?? span.storedFile
                let location: (Source, first: Double)
                if let previous, previous.sound == sound {
                    location = previous.location
                } else {
                    location = try self.source(of: sound, in: directory)
                    previous = (sound, location)
                }
                let (source, first) = location
                slices.append(Slice(source: source, start: first + sourceStart, end: first + sourceEnd, position: start, duration: end - start))
            } catch {
                guard skippingUnreadable else { throw error }
            }
        }
        guard !slices.isEmpty else { throw MeetingSegmentPlaybackError.unavailable }
        return slices
    }
}
