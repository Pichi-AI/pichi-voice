#if os(macOS)
import ApplicationServices
import Foundation

/// Owned by a single recording. The existing microphone scheduler offers work
/// only after binding. AX and image processing never run on the mute queue.
final nonisolated class MeetingCallSpeakerMonitor: @unchecked Sendable {
    typealias PageReader = @Sendable (MeetingCallSpeakerPageProfile, String, MeetingAXDocumentVersion) -> [MeetingCallSpeakerTile]
    let sessionID: MeetingSessionID
    let ownership: MeetingProfileOwnership?
    /// What the user said they are called in calls, frozen when the recording began.
    let ownNames: [String]
    private let readPage: PageReader
    private let lock = NSLock()
    private var timeline = MeetingCallSpeakerTimeline()
    private var ownTile = MeetingCallOwnTileDetector()
    private var pending: Task<Void, Never>?
    private var stopped = false
    private var paused = false
    private var nextRequest = -Double.infinity
    private let clock: @Sendable () -> TimeInterval

    init(sessionID: MeetingSessionID, ownership: MeetingProfileOwnership? = nil, ownNames: [String] = [],
         clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         readPage: @escaping PageReader = { MeetingCallSpeakerAXSource.read($0, document: $1, version: $2) }) {
        self.sessionID = sessionID
        self.ownership = ownership
        self.ownNames = ownNames
        self.readPage = readPage
        self.clock = clock
    }

    static func ownNames(in text: String) -> [String] {
        text.split(separator: ";").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter(MeetingCallSpeakerTimeline.validName).prefix(5).map(\.self)
    }

    static func enabled(for configuration: MeetingCaptureConfiguration) -> Bool {
        configuration.useCallSpeakerNames == true && configuration.mode == .onlineCall
            && configuration.followCallMicrophone != false && configuration.speakerLabelsEnabled != false
            && configuration.audioStorageMode != .memoryOnly && configuration.piiRedactionEnabled != true
            && configuration.maskSavedVoices != true
    }

    func request(_ page: MeetingCallSpeakerPageProfile, document: String, version: MeetingAXDocumentVersion, pair: MeetingBrowserMuteSample? = nil) {
        self.request(pair: pair) { [readPage] in readPage(page, document, version) }
    }

    func request(pair: MeetingBrowserMuteSample? = nil, ownMicrophoneOn: Bool? = nil, isNative: Bool = false,
                 _ read: @escaping @Sendable () async -> [MeetingCallSpeakerTile]) {
        self.lock.withLock {
            let began = self.clock()
            guard !self.stopped, !self.paused, self.pending == nil, began >= self.nextRequest else { return }
            self.nextRequest = began + 0.5
            self.pending = Task.detached(priority: .utility) { [weak self] in
                let tiles = Task.isCancelled ? [] : await read()
                self?.accept(tiles, began: began, pair: pair, ownMicrophoneOn: ownMicrophoneOn, isNative: isNative)
            }
        }
    }

    private func accept(_ tiles: [MeetingCallSpeakerTile], began: TimeInterval, pair: MeetingBrowserMuteSample?,
                        ownMicrophoneOn: Bool?, isNative: Bool) {
        self.lock.withLock {
            self.pending = nil
            guard !self.stopped, !self.paused, !Task.isCancelled else { return }
            self.timeline.marksOnlyCallAudio = isNative
            let elapsed = self.clock() - began
            self.nextRequest = began + min(1.5, max(0.5, elapsed * 3))
            // Taking a picture of the call window needs most of a second on a busy Mac.
            if (0...1.5).contains(elapsed) {
                self.timeline.add(tiles, at: began, pairRevision: pair?.currentPairRevision)
            } else {
                self.timeline.addPresence(tiles, at: began)
            }
            if !self.timeline.knowsOwnTile, let own = self.ownTile.observe(tiles, ownMicrophoneOn: ownMicrophoneOn) {
                self.timeline.recognizeOwn(own)
            }
        }
    }

    func joinCurrentRead() async {
        let task = self.lock.withLock { self.pending }
        await task?.value
    }

    func setPaused(_ value: Bool) {
        self.lock.withLock {
            guard !self.stopped, self.paused != value else { return }
            self.paused = value
            self.timeline.interrupt(at: self.clock())
            self.ownTile = .init()
            if value { self.pending?.cancel() }
        }
    }

    /// A terminal call event can arrive well before the user stops the recorder.
    /// Close admission synchronously. The observation owner still joins the task on stop.
    @discardableResult
    func retire() -> Task<Void, Never>? {
        let pending = self.lock.withLock {
            self.stopped = true
            return self.pending
        }
        pending?.cancel()
        return pending
    }

    func stop() async {
        await self.retire()?.value
    }

    func takeTimeline() -> MeetingCallSpeakerTimeline? {
        self.lock.withLock {
            guard self.stopped, !self.timeline.isEmpty else { return nil }
            defer { self.timeline = .init() }
            return self.timeline
        }
    }
}

nonisolated enum MeetingCallSpeakerAXSource {
    static func read(_ profile: MeetingCallSpeakerPageProfile, document: String,
                     version: MeetingAXDocumentVersion) -> [MeetingCallSpeakerTile] {
        guard AXIsProcessTrusted(), let area = version.frames.last else { return [] }
        let surface = MeetingCommunicationAXHierarchy<AXUIElement>.Surface(
            document: document,
            urlFingerprint: version.urlFingerprint,
            frames: version.frames,
            controls: [],
            embeddedFingerprint: version.embeddedFingerprint
        )
        var reader = MeetingMuteControlLocator.Reader()
        reader.nodesRemaining = 1_500
        reader.attributesRemaining = 5_000
        guard (try? surface.stillOwnsFrames(reader: &reader)) == true else { return [] }
        var page = MeetingCallSpeakerPage<MeetingMuteControlLocator.Reader>(profile: profile)
        let reading = page.read(root: area, reader: &reader)
        guard reading.status == .complete, (try? surface.stillOwnsFrames(reader: &reader)) == true else { return [] }
        return reading.tiles
    }
}
#endif
