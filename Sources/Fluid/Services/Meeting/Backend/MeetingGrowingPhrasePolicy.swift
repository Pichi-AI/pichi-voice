import Foundation
import Metal

/// How a phrase is recognized while it is still being spoken.
nonisolated struct MeetingGrowingPhrasePolicy: Sendable, Equatable {
    /// Seconds of new speech before the next pass. A slow device waits `rest` times the
    /// duration of its last pass, within these bounds.
    let wait: ClosedRange<TimeInterval>
    let rest: Double
    /// On a slow device a pass hears only the end of the phrase.
    let hearsOnlyTheEnd: Bool
    /// A sentence is finished once this much was heard after it.
    var heardAfter: TimeInterval = 2

    /// Every three seconds the whole phrase again.
    static let wholePhrase = Self(wait: 3...3, rest: 0, hearsOnlyTheEnd: false)
    /// An iPhone or iPad that is hot or saves its battery, or whose model has not shown yet that it keeps up with speech.
    static let calm = Self(wait: 3...3, rest: 0, hearsOnlyTheEnd: true)
    /// Text for the screen of an iPhone or iPad. A pass every half second kept the processor of an
    /// older iPad busy for 80 percent of a recording. At this pace it is a little over 40 percent, the
    /// words come 0.7 seconds later, and in replays of 2001 words 22 instead of 34 differed from a whole pass.
    /// A sentence settled with less speech after it changed more words and none of them sooner.
    static let screen = Self(wait: 1.5...3, rest: 2, hearsOnlyTheEnd: true, heardAfter: 5)
    /// Another app acts on single words, so each word is needed soon after it was spoken.
    static let reader = Self(wait: 0.75...3, rest: 2, hearsOnlyTheEnd: true)

    /// A hot device recognizes less often: the recording is worth more than quick text. So does one in
    /// Low Power Mode, unless another app waits for the words.
    static func forDevice(isRead: Bool, keepsUp: Bool, savesPower: Bool, thermalState: ProcessInfo.ThermalState) -> Self {
        guard thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue else { return .calm }
        if isRead { return .reader }
        return keepsUp && !savesPower ? .screen : .calm
    }

    /// Whether an early pass over the whole phrase may stand in when the last one hears nothing.
    /// The first second of a noise can sound like a letter, so of the quick passes
    /// only one in three seconds counts, as with a calm pace.
    func mayBeSaved(draftOf samples: Int, after saved: Int) -> Bool {
        self.rest == 0 || samples - saved >= 48_000
    }
}

/// Another app on this device that reads the live text. While it does, the text is recognized
/// as soon as it is spoken, even when nobody looks at this app.
final nonisolated class MeetingLiveTextAudience: @unchecked Sendable {
    static let shared = MeetingLiveTextAudience()
    /// An event stream counts as long as it is open, with a sign every 15 seconds; a long poll
    /// shows itself at least every 25.
    static let patience: TimeInterval = 30

    private let lock = NSLock()
    private var lastSign: TimeInterval?

    func isReading(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        self.lock.withLock { self.lastSign = now }
    }

    func isPresent(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        self.lock.withLock { self.lastSign.map { now - $0 < Self.patience } ?? false }
    }

    /// Drafts are recognized for somebody who gets them: the reader, or this app on the screen.
    func wantsDrafts(now: TimeInterval = ProcessInfo.processInfo.systemUptime, savesPower: Bool = false,
                     isOnScreen: () async -> Bool) async -> Bool {
        if self.isPresent(now: now) { return true }
        if self.waitsForPhrases(now: now, savesPower: savesPower) { return false }
        return await isOnScreen()
    }

    /// In Low Power Mode an older device recognizes every phrase once, when it is over. On an iPad of 2017
    /// 110 s of speech take 180 s of processor time, 158 s at the calm pace and 112 s without drafts.
    /// Another app that reads the text still gets them.
    func waitsForPhrases(now: TimeInterval = ProcessInfo.processInfo.systemUptime,
                         savesPower: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled,
                         isOlderDevice: Bool = MeetingLiveTextAudience.isOlderDevice) -> Bool {
        savesPower && isOlderDevice && !self.isPresent(now: now)
    }

    /// Before the A14 and the M1. The same line separates the chips whose GPU is worth using for speech.
    static let isOlderDevice = MTLCreateSystemDefaultDevice()?.supportsFamily(.apple7) != true
}

/// Whether a speech model keeps up with speech on this device. Its own passes tell, not a list of
/// devices or models: one model can need ten seconds where another needs half a second.
final nonisolated class MeetingRecognizerSpeed: @unchecked Sendable {
    nonisolated enum Speed: String, Sendable { case quick, slow }
    static let shared = MeetingRecognizerSpeed()
    static let key = "MeetingRecognizerSpeed"
    /// One slow pass can come from other work of the device.
    private static let slowInARow = 2

    private let lock = NSLock()
    private let defaults: UserDefaults
    private var slowPasses: [String: Int] = [:]

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    /// Nil until the model has recognized something on this device.
    func speed(of modelID: String) -> Speed? {
        self.lock.withLock { self.saved[modelID].flatMap(Speed.init) }
    }

    /// A pass is slow when it takes more than a second and more than a third of the speech it heard.
    func measured(_ seconds: TimeInterval, heard: TimeInterval, by modelID: String) {
        guard seconds.isFinite, seconds >= 0, heard > 0 else { return }
        self.lock.withLock {
            let isSlow = seconds > max(1, heard / 3)
            self.slowPasses[modelID] = isSlow ? self.slowPasses[modelID, default: 0] + 1 : 0
            let speed: Speed = isSlow ? .slow : .quick
            var saved = self.saved
            guard saved[modelID] != speed.rawValue, !isSlow || self.slowPasses[modelID, default: 0] >= Self.slowInARow else { return }
            saved[modelID] = speed.rawValue
            self.defaults.set(saved, forKey: Self.key)
        }
    }

    private var saved: [String: String] { self.defaults.dictionary(forKey: Self.key) as? [String: String] ?? [:] }
}
